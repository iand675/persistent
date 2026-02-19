{-# LANGUAGE OverloadedStrings #-}

-- | Low-level PostgreSQL connection wrapper with server version info.
--
-- Wraps 'LibPQ.Connection' and provides pipeline mode primitives.
module Database.Persist.Postgresql.Pipeline.Internal
    ( PgConn (..)
    , FetchMode (..)
    , openPgConn
    , closePgConn
    , pgSendQueryParams
    , pgGetResult
    , pgEnterPipelineMode
    , pgExitPipelineMode
    , pgPipelineSync
    , pgPipelineStatus
    , pgFlush
    , pgSendFlushRequest
    , pgRecvResult
    , PipelineError (..)
    ) where

import Control.Exception (Exception, throwIO)
import Control.Monad (when)
import Data.ByteString (ByteString)
import qualified Data.ByteString.Char8 as B8
import Data.IORef
import Data.List.NonEmpty (NonEmpty (..))
import Data.Maybe (mapMaybe)
import GHC.Conc (threadWaitWrite)
import System.IO.Unsafe (unsafeInterleaveIO)
import qualified Database.PostgreSQL.LibPQ as LibPQ

import Database.Persist.Postgresql.Internal.PgType (OidCache, emptyOidCache)
import Database.Persist.Postgresql.Pipeline.FFI (hasChunkedRowsSupport)

-- | Controls how query result rows are fetched from the server.
data FetchMode
    = FetchAll
      -- ^ Default.  The server returns the entire result set in a single
      -- @PGresult@.  Simplest and fastest for small\/medium result sets,
      -- but the full result must fit in memory.
    | FetchSingleRow
      -- ^ Single-row mode (@PQsetSingleRowMode@).  Each @PGresult@ contains
      -- exactly one row (status @PGRES_SINGLE_TUPLE@).  Lowest memory
      -- footprint but highest per-row allocation overhead.  Works with
      -- any PostgreSQL\/libpq version.
    | FetchChunked !Int
      -- ^ Chunked mode (@PQsetChunkedRowsMode@, PG17+ libpq).  Each
      -- @PGresult@ contains up to the given number of rows (status
      -- @PGRES_TUPLES_CHUNK@).  Good balance of bounded memory and reduced
      -- allocation overhead.
      --
      -- If the linked libpq does not support chunked mode, this is
      -- automatically downgraded to 'FetchSingleRow' at connection time.
    deriving (Eq, Show)

-- | A PostgreSQL connection with cached server version info.
--
-- Pipeline mode is always on. The 'pgPending' counter tracks how many
-- fire-and-forget query results have not yet been read. These are drained
-- at query time ('stmtQuery') or transaction boundaries ('connCommit',
-- 'connRollback').
data PgConn = PgConn
    { pgConn      :: !LibPQ.Connection
    , pgVersion   :: !(NonEmpty Word)
    , pgPending   :: !(IORef [LibPQ.Result])
      -- ^ All outstanding pipeline results (lazy thunks popped from
      -- 'pgReplies').  Both fire-and-forget DML ('execute'') and lazy
      -- reads ('pipelinedSend') append here.  'drainPending' forces,
      -- error-checks, and frees all of them.  Double-free is safe
      -- because 'LibPQ.Result' is a 'ForeignPtr' -- 'unsafeFreeResult'
      -- is idempotent.
      --
      -- Stored in reverse order (newest first) for O(1) append.
    , pgFetchMode :: !FetchMode
      -- ^ Row fetch strategy for SELECT-like queries on this connection.
    , pgOidCache  :: !(IORef OidCache)
      -- ^ Cache for dynamically-discovered type OIDs (custom enums,
      -- composites, domains).  Starts empty; future custom-type support
      -- can populate it at connection time or on first encounter.
      -- Use 'resolveOid' from "Database.Persist.Postgresql.Internal.PgType"
      -- to consult both the built-in table and this cache.
    , pgReplies   :: !(IORef [LibPQ.Result])
      -- ^ Lazy reply stream (Hedis-style).  Each element, when forced,
      -- flushes the send buffer and reads one pipeline result + NULL
      -- separator from the connection.  Created at connection time via
      -- 'unsafeInterleaveIO'.  Used by 'pgRecvResult' which pops the
      -- head lazily (without forcing the IO) so that back-to-back reads
      -- are automatically pipelined.
    }

-- | Errors from pipeline operations.
data PipelineError
    = PipelineExecError !ByteString
    -- ^ Error message from a failed query
    | PipelineModeError !String
    -- ^ Error entering/exiting pipeline mode
    deriving (Show)

instance Exception PipelineError

-- | Resolve the requested 'FetchMode', downgrading 'FetchChunked' to
-- 'FetchSingleRow' when the linked libpq doesn't support it.
resolveFetchMode :: FetchMode -> IO FetchMode
resolveFetchMode fm@FetchAll         = return fm
resolveFetchMode fm@FetchSingleRow   = return fm
resolveFetchMode fm@(FetchChunked _) = do
    ok <- hasChunkedRowsSupport
    if ok
        then return fm
        else return FetchSingleRow

-- | Open a libpq connection, detect the server version, and enter pipeline mode.
--
-- The 'FetchMode' is resolved (see 'resolveFetchMode') and stored in the
-- returned 'PgConn'.
openPgConn :: FetchMode -> ByteString -> IO PgConn
openPgConn requestedMode connStr = do
    conn <- LibPQ.connectdb connStr
    st <- LibPQ.status conn
    case st of
        LibPQ.ConnectionOk -> do
            ver <- getServerVersionLibPQ conn
            -- Enable nonblocking mode before entering pipeline mode.
            -- In blocking mode, pipeline operations risk deadlock when
            -- both client and server buffers fill simultaneously.
            nbOk <- LibPQ.setnonblocking conn True
            when (not nbOk) $ do
                LibPQ.finish conn
                fail "persistent-postgresql-ng: failed to set nonblocking mode"
            pending <- newIORef ([] :: [LibPQ.Result])
            oidCache <- newIORef emptyOidCache
            mode <- resolveFetchMode requestedMode
            repliesRef <- newIORef []
            let pc = PgConn
                    { pgConn      = conn
                    , pgVersion   = ver
                    , pgPending   = pending
                    , pgFetchMode = mode
                    , pgOidCache  = oidCache
                    , pgReplies   = repliesRef
                    }
            replies <- mkReplyStream pc
            writeIORef repliesRef replies
            ok <- pgEnterPipelineMode pc
            if ok
                then return pc
                else do
                    LibPQ.finish conn
                    fail "persistent-postgresql-ng: failed to enter pipeline mode"
        _ -> do
            merr <- LibPQ.errorMessage conn
            LibPQ.finish conn
            let msg = maybe "Unknown connection error" B8.unpack merr
            fail $ "persistent-postgresql-ng: connection failed: " ++ msg

-- | Close a libpq connection. Exits pipeline mode first.
closePgConn :: PgConn -> IO ()
closePgConn pc = do
    -- Best-effort: exit pipeline mode before closing.
    -- If there are pending results, pipelineSync + drain them first.
    pendingList <- readIORef (pgPending pc)
    when (not (null pendingList)) $ do
        _ <- pgPipelineSync pc
        drainToSyncClose (pgConn pc)
    _ <- pgExitPipelineMode pc
    LibPQ.finish (pgConn pc)
  where
    -- Drain results until PipelineSync, ignoring all errors.
    drainToSyncClose conn = do
        mret <- LibPQ.getResult conn
        case mret of
            Nothing -> drainToSyncClose conn  -- NULL separator, keep reading
            Just ret -> do
                st <- LibPQ.resultStatus ret
                LibPQ.unsafeFreeResult ret
                case st of
                    LibPQ.PipelineSync -> return ()
                    _ -> drainToSyncClose conn

-- | Send a query in pipeline mode (non-blocking).
pgSendQueryParams
    :: PgConn
    -> ByteString
    -> [Maybe (LibPQ.Oid, ByteString, LibPQ.Format)]
    -> LibPQ.Format
    -> IO Bool
pgSendQueryParams pc sql params resultFmt =
    LibPQ.sendQueryParams (pgConn pc) sql params resultFmt

-- | Get the next result from the connection (for pipeline mode).
pgGetResult :: PgConn -> IO (Maybe LibPQ.Result)
pgGetResult = LibPQ.getResult . pgConn

-- | Enter pipeline mode.
pgEnterPipelineMode :: PgConn -> IO Bool
pgEnterPipelineMode = LibPQ.enterPipelineMode . pgConn

-- | Exit pipeline mode.
pgExitPipelineMode :: PgConn -> IO Bool
pgExitPipelineMode = LibPQ.exitPipelineMode . pgConn

-- | Insert a sync point in pipeline mode.
pgPipelineSync :: PgConn -> IO Bool
pgPipelineSync = LibPQ.pipelineSync . pgConn

-- | Get the current pipeline status.
pgPipelineStatus :: PgConn -> IO LibPQ.PipelineStatus
pgPipelineStatus = LibPQ.pipelineStatus . pgConn

-- | Flush the client send buffer, waiting for socket writability as needed.
-- In nonblocking mode, 'LibPQ.flush' may return 'FlushWriting' when the
-- socket's send buffer is full. We wait for writability using GHC's I/O
-- manager ('threadWaitWrite'), then consume any pending server data
-- ('consumeInput') to prevent the server from blocking on its send buffer,
-- and retry.
-- Throws 'PipelineExecError' on failure.
pgFlush :: PgConn -> IO ()
pgFlush pc = do
    st <- LibPQ.flush (pgConn pc)
    case st of
        LibPQ.FlushOk      -> return ()
        LibPQ.FlushFailed  -> throwIO $ PipelineExecError "flush failed"
        LibPQ.FlushWriting -> do
            mfd <- LibPQ.socket (pgConn pc)
            case mfd of
                Nothing -> throwIO $ PipelineExecError "flush: no socket"
                Just fd -> flushLoop fd
  where
    flushLoop fd = do
        threadWaitWrite fd
        -- Consume any pending server data to prevent server-side blocking.
        -- The server may be unable to read our data because its send buffer
        -- is full with results we haven't consumed yet.
        _ <- LibPQ.consumeInput (pgConn pc)
        st <- LibPQ.flush (pgConn pc)
        case st of
            LibPQ.FlushOk      -> return ()
            LibPQ.FlushFailed  -> throwIO $ PipelineExecError "flush failed"
            LibPQ.FlushWriting -> flushLoop fd

-- | Send a request for the server to flush its output buffer.
-- In pipeline mode, the server buffers results until it receives a
-- Sync or FlushRequest message.
pgSendFlushRequest :: PgConn -> IO Bool
pgSendFlushRequest = LibPQ.sendFlushRequest . pgConn

-- | Pop the next result from the lazy reply stream without forcing the
-- read.  The actual flush+read happens when the returned 'LibPQ.Result'
-- is evaluated (via 'unsafeInterleaveIO').
--
-- Uses @head@/@tail@ instead of pattern matching to avoid forcing the
-- cons cell -- this is the key to Hedis-style automatic pipelining.
-- @atomicModifyIORef@ stores @tail xs@ and returns @head xs@ as
-- unevaluated thunks.  The actual IO fires only when the caller
-- inspects the returned 'LibPQ.Result'.
pgRecvResult :: PgConn -> IO LibPQ.Result
pgRecvResult pc = atomicModifyIORef (pgReplies pc) (\xs -> (tail xs, head xs))
{-# INLINE pgRecvResult #-}

-- | Build the infinite lazy reply stream.  Each cons cell, when forced,
-- flushes the send buffer and reads one query result (result + NULL
-- separator) from the connection.
mkReplyStream :: PgConn -> IO [LibPQ.Result]
mkReplyStream pc = go
  where
    go = unsafeInterleaveIO $ do
        -- Flush the send buffer so the server sees all queued queries.
        _ <- LibPQ.sendFlushRequest (pgConn pc)
        pgFlush pc
        -- Read one result.
        mret <- LibPQ.getResult (pgConn pc)
        case mret of
            Nothing -> do
                -- No result available -- shouldn't happen in a well-formed
                -- pipeline, but protect against it.
                rest <- go
                return rest
            Just ret -> do
                st <- LibPQ.resultStatus ret
                case st of
                    LibPQ.CommandOk -> do
                        -- DML result (INSERT/UPDATE/DELETE).
                        -- Consume the NULL separator.
                        _ <- LibPQ.getResult (pgConn pc)
                        rest <- go
                        return (ret : rest)
                    LibPQ.TuplesOk -> do
                        -- Query result (SELECT).
                        -- Consume the NULL separator.
                        _ <- LibPQ.getResult (pgConn pc)
                        rest <- go
                        return (ret : rest)
                    _ -> do
                        -- Error or other status -- still consume separator
                        -- and include in stream (caller handles errors).
                        _ <- LibPQ.getResult (pgConn pc)
                        rest <- go
                        return (ret : rest)

-- | Get the server version from a libpq connection.
--
-- Uses @LibPQ.serverVersion@ which returns an integer encoding like @140005@
-- for version 14.0.5 (major * 10000 + minor * 100 + patch).
getServerVersionLibPQ :: LibPQ.Connection -> IO (NonEmpty Word)
getServerVersionLibPQ conn = do
    v <- LibPQ.serverVersion conn
    let ver = fromIntegral v
        major = ver `div` 10000
        minor = (ver `mod` 10000) `div` 100
        patch = ver `mod` 100
    if ver == 0
        then
            -- Fallback: if serverVersion returns 0, try querying
            getServerVersionQuery conn
        else
            return $ major :| [minor, patch]

-- | Fallback: query the server version via SQL.
getServerVersionQuery :: LibPQ.Connection -> IO (NonEmpty Word)
getServerVersionQuery conn = do
    mret <- LibPQ.exec conn "SHOW server_version"
    case mret of
        Nothing -> return $ 9 :| [4]  -- Default to minimum supported
        Just ret -> do
            st <- LibPQ.resultStatus ret
            case st of
                LibPQ.TuplesOk -> do
                    mbs <- LibPQ.getvalue ret (LibPQ.toRow (0 :: Int)) (LibPQ.toColumn (0 :: Int))
                    LibPQ.unsafeFreeResult ret
                    case mbs of
                        Nothing -> return $ 9 :| [4]
                        Just bs -> case parseVersionBS bs of
                            Just v -> return v
                            Nothing -> return $ 9 :| [4]
                _ -> do
                    LibPQ.unsafeFreeResult ret
                    return $ 9 :| [4]

-- | Parse a version string like "14.5" or "14.5.1" from a ByteString.
parseVersionBS :: ByteString -> Maybe (NonEmpty Word)
parseVersionBS bs =
    let parts = B8.split '.' bs
        nums = mapMaybe readWord parts
    in case nums of
        (x:xs) -> Just (x :| xs)
        [] -> Nothing
  where
    readWord s = case reads (B8.unpack s) of
        [(n, "")] -> Just n
        _ -> Nothing
