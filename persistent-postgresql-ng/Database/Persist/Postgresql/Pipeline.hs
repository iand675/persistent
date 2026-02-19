{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE DerivingVia #-}
{-# LANGUAGE DeriveDataTypeable #-}
{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE StandaloneDeriving #-}
{-# LANGUAGE TupleSections #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE TypeOperators #-}
{-# LANGUAGE ViewPatterns #-}

{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE UndecidableInstances #-}

-- | A pipelined PostgreSQL backend for persistent.
--
-- Uses binary wire protocol via @postgresql-libpq@ and @postgresql-binary@,
-- with support for libpq pipeline mode.
module Database.Persist.Postgresql.Pipeline
    ( -- * Backend types
      PostgreSQLBackend
    , ReadBackend (..)
    , WriteBackend (..)
    , readToWrite
    , readToUnknown
    , writeToUnknown
      -- * Connection pools
    , withPostgresqlPipelinePool
    , createPostgresqlPipelinePool
    , withPostgresqlPipelineConn
      -- * Re-exports from persistent
    , module Database.Persist.Sql
    , ConnectionString
      -- * Configuration
      -- $configuration
    , PipelineSettings
      -- ** Construction
    , defaultPipelineSettings
    , singleRowSettings
    , chunkedSettings
      -- ** Fields
    , pipelineFetchMode
    , pipelineConnStr
    , pipelinePoolSize
    , FetchMode (..)
    , PostgresConf (..)
    , PostgresConfHooks (..)
    , defaultPostgresConfHooks
      -- * Upsert utilities
    , HandleUpdateCollision
    , copyField
    , copyUnlessNull
    , copyUnlessEmpty
    , copyUnlessEq
    , excludeNotEqualToOriginal
    , upsertWhere
    , upsertManyWhere
      -- * Misc utilities
    , PgInterval (..)
    , tableName
    , fieldName
    , mockMigration
    , migrateEnableExtension
      -- * Optimized batch operations
    , getManyKeys
    , deleteManyKeys
    , insertManyUnnest
    , insertManyUnnest_
    , putManyUnnest
    , repsertManyUnnest
      -- * Pipeline mode
    , withPipeline
    , flushPipeline
      -- * Pipeline-aware raw execution
    , rawExecuteSync
    , rawExecuteNoReturn
      -- * Raw access
    , RawPostgresqlPipeline (..)
    , createRawPostgresqlPipelinePool
      -- * Backend creation
    , createBackend
      -- * Low-level access (for testing)
    , getPipelineConn
    , inlineAndRewrite
    , collapseInClauses
    ) where

import qualified Database.PostgreSQL.LibPQ as LibPQ

import Control.Exception (throwIO)
import Control.Monad
import Control.Monad.IO.Unlift (MonadIO (..), MonadUnliftIO)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Logger (MonadLoggerIO, runNoLoggingT)
import Control.Monad.Trans.Reader (ReaderT (..), ask, asks, runReaderT)
import Control.Monad.Trans.Writer (WriterT (..), runWriterT)
import qualified Data.Foldable as Foldable
import qualified Data.List.NonEmpty as NEL
import Data.Proxy (Proxy (..))

import Data.Acquire (Acquire, mkAcquire)
import qualified Data.Aeson as A
import Data.Aeson (FromJSON(..), ToJSON(..), (.:), (.:?), (.!=), withObject)
import Data.Aeson.Types (modifyFailure)
import GHC.Generics (Generic)
import Data.ByteString (ByteString)
import qualified Data.ByteString.Builder as BB
import qualified Data.ByteString.Char8 as B8
import qualified Data.ByteString.Lazy as LBS
import Data.Conduit
import Data.Data (Data)
import Data.Either (partitionEithers)
import Data.IORef
import Data.Int (Int64)
import Data.Maybe (fromMaybe)
import Data.Function (on)
import Data.List (nubBy, transpose)
import Data.List.NonEmpty (NonEmpty)
import qualified Data.Map as Map
import qualified Data.Monoid as Monoid
import Data.Pool (Pool)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as T
import qualified Data.Text.IO as TIO
import System.Environment (getEnvironment)

import Database.Persist.Class.PersistUnique (persistUniqueKeyValues)
import Database.Persist.Compatible
import qualified Data.Vault.Strict as Vault
import Database.Persist.Postgresql.Internal
import Database.Persist.Postgresql.Pipeline.Internal
import Database.Persist.Postgresql.Pipeline.FFI
    ( rawResultStatusInt
    , setChunkedRowsMode
    , pattern PGRES_SINGLE_TUPLE
    , pattern PGRES_TUPLES_OK
    , pattern PGRES_TUPLES_CHUNK
    , pattern PGRES_FATAL_ERROR
    )
import Database.Persist.DirectDecode
    (FromRow (..), RowDecoder (..), newCounter, runRowReaderCPS, runRowDecoderCPS)
import Database.Persist.Postgresql.Internal.Decoding (decodePersistValue)
import Database.Persist.Postgresql.Internal.DirectDecode (PgRowEnv (..))
import Database.Persist.Postgresql.Internal.DirectEncode (PgParam (..), pgParamToLibPQ)
import Database.Persist.Postgresql.Internal.Encoding (encodePersistValue)
import Database.Persist.Postgresql.Internal.Placeholders
    (skipStringLiteral, skipQuotedIdent, skipBlockComment, ParamStyle (..), detectParamStyle, rewritePlaceholders)
import Database.Persist.Postgresql.Internal.PgType (OidCache, PgType, emptyOidCache, fromOid)
import Database.Persist.Sql.DirectRaw (HasDirectQuery (..))
import Database.Persist.SqlBackend.Internal
    (SqlBackend (..), DirectQueryCap (..))
import qualified Data.Vector as V
import Database.Persist.Sql hiding (readToWrite, readToUnknown, writeToUnknown)
import qualified Database.Persist.Sql.Util as Util
import Database.Persist.SqlBackend
import System.IO.Unsafe (unsafeInterleaveIO, unsafePerformIO)

-- | A @libpq@ connection string.  A simple example of connection
-- string would be @\"host=localhost port=5432 user=test
-- dbname=test password=test\"@.  Please read libpq's
-- documentation at
-- <https://www.postgresql.org/docs/current/static/libpq-connect.html>
-- for more details on how to create such strings.
type ConnectionString = ByteString

-- $configuration
--
-- 'PipelineSettings' is an opaque configuration record.  Start from
-- 'defaultPipelineSettings' (or a convenience smart constructor like
-- 'singleRowSettings' / 'chunkedSettings') and customise individual
-- fields with record update syntax:
--
-- @
-- mySettings :: PipelineSettings
-- mySettings = defaultPipelineSettings
--     { pipelineFetchMode = FetchChunked 500
--     , pipelinePoolSize  = 10
--     , pipelineConnStr   = \"host=localhost dbname=mydb\"
--     }
-- @
--
-- The constructor is intentionally hidden so that new fields can be
-- added (with defaults) in future releases without breaking
-- downstream code that uses record updates.

-- | Configuration for a pipelined PostgreSQL backend.
--
-- Construct via 'defaultPipelineSettings', 'singleRowSettings', or
-- 'chunkedSettings', then tweak with 'setFetchMode', 'setConnStr',
-- and 'setPoolSize'.  The constructor is not exported; use the
-- accessor functions to read values.
data PipelineSettings = MkPipelineSettings
    { pipelineFetchMode :: !FetchMode
      -- ^ How SELECT-like query results are fetched.  Default: 'FetchAll'.
    , pipelineConnStr   :: !ConnectionString
      -- ^ libpq connection string.  Default: @\"\"@ (empty -- uses libpq
      -- defaults \/ environment variables).
    , pipelinePoolSize  :: !Int
      -- ^ Number of connections in the pool.  Default: @1@.
    }

-- | Sensible defaults: 'FetchAll', empty connection string, pool size 1.
defaultPipelineSettings :: PipelineSettings
defaultPipelineSettings = MkPipelineSettings
    { pipelineFetchMode = FetchAll
    , pipelineConnStr   = ""
    , pipelinePoolSize  = 1
    }

-- | 'FetchSingleRow' preset.  One row per @PGresult@ -- lowest memory,
-- works with every PostgreSQL version.
singleRowSettings :: ConnectionString -> Int -> PipelineSettings
singleRowSettings cstr poolSz = MkPipelineSettings
    { pipelineFetchMode = FetchSingleRow
    , pipelineConnStr   = cstr
    , pipelinePoolSize  = poolSz
    }

-- | 'FetchChunked' preset.  Up to @chunkSize@ rows per @PGresult@ -- good
-- balance of bounded memory and low allocation overhead.  Requires
-- libpq >= 17; automatically falls back to 'FetchSingleRow' otherwise.
chunkedSettings :: Int -> ConnectionString -> Int -> PipelineSettings
chunkedSettings chunkSize cstr poolSz = MkPipelineSettings
    { pipelineFetchMode = FetchChunked chunkSize
    , pipelineConnStr   = cstr
    , pipelinePoolSize  = poolSz
    }

-- | Create a PostgreSQL connection pool and run the given action.
--
-- @
-- withPostgresqlPipelinePool settings $ \\pool ->
--     runSqlPool (selectList [] []) pool
-- @
withPostgresqlPipelinePool
    :: (MonadLoggerIO m, MonadUnliftIO m)
    => PipelineSettings
    -> (Pool (WriteBackend PostgreSQLBackend) -> m a)
    -> m a
withPostgresqlPipelinePool settings =
    withSqlPool (openPipelineWith settings) (pipelinePoolSize settings)

-- | Create a PostgreSQL connection pool (returned, not bracketed).
createPostgresqlPipelinePool
    :: (MonadUnliftIO m, MonadLoggerIO m)
    => PipelineSettings
    -> m (Pool (WriteBackend PostgreSQLBackend))
createPostgresqlPipelinePool settings =
    createSqlPool (openPipelineWith settings) (pipelinePoolSize settings)

-- | Open a single pipelined PostgreSQL connection and run the given action.
withPostgresqlPipelineConn
    :: (MonadUnliftIO m, MonadLoggerIO m)
    => PipelineSettings
    -> (WriteBackend PostgreSQLBackend -> m a)
    -> m a
withPostgresqlPipelineConn settings =
    withSqlConn (openPipelineWith settings)

-- | Open a pipelined connection with the given settings, returning a
-- write-capable backend.
openPipelineWith :: PipelineSettings -> LogFunc -> IO (WriteBackend PostgreSQLBackend)
openPipelineWith settings logFunc = do
    pc <- openPgConn (pipelineFetchMode settings) (pipelineConnStr settings)
    smap <- newIORef mempty
    return $ WriteBackend $ PostgreSQLBackend $
        createBackend logFunc (pgVersion pc) smap pc

-- | Create the backend given a logging function, server version,
-- mutable statement cell, and connection.
createBackend
    :: LogFunc
    -> NonEmpty Word
    -> IORef (Map.Map Text Statement)
    -> PgConn
    -> SqlBackend
createBackend logFunc serverVersion smap pc =
    maybe id setConnPutManySql (upsertFunction putManySql serverVersion) $
        maybe id setConnUpsertSql (upsertFunction upsertSql' serverVersion) $
            setConnInsertManySql insertManySql' $
                maybe id setConnRepsertManySql (upsertFunction repsertManySql serverVersion) $
                    modifyConnVault (Vault.insert underlyingConnectionKey pc) $
                        setDirectQueryCap pc $
                        mkSqlBackend
                            MkSqlBackendArgs
                                { connPrepare = prepare' pc
                                , connStmtMap = smap
                                , connInsertSql = insertSql'
                                , connClose = closePgConn pc
                                , connMigrateSql = migrate' emptyBackendSpecificOverrides
                                , connBegin = \_ mIsolation -> do
                                    -- Safety: drain any leftover pending results
                                    -- from a previous session that didn't go through
                                    -- COMMIT/ROLLBACK (e.g. runSqlPoolNoTransaction).
                                    -- Zero-cost when pgPending == 0.
                                    drainPending pc
                                    -- Fire-and-forget: BEGIN is pipelined with the
                                    -- first user query for zero extra round-trips.
                                    let isolationStr = case mIsolation of
                                            Nothing -> ""
                                            Just ReadUncommitted -> " ISOLATION LEVEL READ COMMITTED"
                                            Just ReadCommitted   -> " ISOLATION LEVEL READ COMMITTED"
                                            Just RepeatableRead  -> " ISOLATION LEVEL REPEATABLE READ"
                                            Just Serializable    -> " ISOLATION LEVEL SERIALIZABLE"
                                    ok <- pgSendQueryParams pc ("BEGIN" <> isolationStr) [] LibPQ.Binary
                                    unless ok $ throwIO $ PipelineExecError "failed to send BEGIN"
                                    beginReply <- pgRecvResult pc
                                    modifyIORef (pgPending pc) (beginReply :)
                                , connCommit = \_ -> do
                                    -- Drain all outstanding results (lazy + fire-and-forget).
                                    drainPending pc
                                    -- Send COMMIT + sync, read COMMIT result + sync marker.
                                    ok <- pgSendQueryParams pc "COMMIT" [] LibPQ.Binary
                                    unless ok $ throwIO $ PipelineExecError "failed to send COMMIT"
                                    ok2 <- pgPipelineSync pc
                                    unless ok2 $ throwIO $ PipelineModeError "failed to sync pipeline"
                                    commitReply <- pgRecvResult pc
                                    st <- LibPQ.resultStatus commitReply
                                    LibPQ.unsafeFreeResult commitReply
                                    drainSyncResult pc
                                    case st of
                                        LibPQ.FatalError -> throwIO $ PipelineExecError "COMMIT failed"
                                        _ -> return ()
                                , connRollback = \_ -> do
                                    -- Drain all outstanding results.
                                    drainPending pc
                                    ok <- pgSendQueryParams pc "ROLLBACK" [] LibPQ.Binary
                                    unless ok $ throwIO $ PipelineExecError "failed to send ROLLBACK"
                                    ok2 <- pgPipelineSync pc
                                    unless ok2 $ throwIO $ PipelineModeError "failed to sync pipeline"
                                    drainToSync pc
                                    writeIORef (pgPending pc) []
                                , connEscapeFieldName = escapeF
                                , connEscapeTableName = escapeE . getEntityDBName
                                , connEscapeRawName = escape
                                , connNoLimit = "LIMIT ALL"
                                , connRDBMS = "postgresql"
                                , connLimitOffset = decorateSQLWithLimitOffset "LIMIT ALL"
                                , connLogFunc = logFunc
                                }

-- | Install the direct-query capability for PgRowEnv.
--
-- The 'DirectQueryCap' receives a pre-built 'RowDecoder' from the call
-- site (produced by 'lookupDirectDecoder').  The backend just sends the
-- query, builds 'PgRowEnv' per row, and applies the decoder.
setDirectQueryCap :: PgConn -> SqlBackend -> SqlBackend
setDirectQueryCap pc' sb = sb { connDirectQueryCap = Just cap }
  where
    cap = MkDirectQueryCap (Proxy @PgRowEnv) $ \decoder sql pvs -> do
        let sqlBS = T.encodeUtf8 sql
        drainPending pc'
        cache <- readIORef (pgOidCache pc')
        let params = map encodePersistValue pvs
        ok <- case detectParamStyle sqlBS of
            QuestionMarkParams ->
                let (rewritten, _) = rewritePlaceholders sqlBS
                in pgSendQueryParams pc' rewritten params LibPQ.Binary
            NumberedParams _ ->
                pgSendQueryParams pc' sqlBS params LibPQ.Binary
        unless ok $ do
            merr <- LibPQ.errorMessage (pgConn pc')
            throwIO $ PipelineExecError (fromMaybe "sendQueryParams failed" merr)
        _ <- pgSendFlushRequest pc'
        pgFlush pc'
        ret <- readOneQueryResult pc'
        colTypes <- getColumnPgTypes ret
        rowCount <- LibPQ.ntuples ret
        results <- decodeAllRows decoder ret rowCount colTypes cache
        LibPQ.unsafeFreeResult ret
        pure results

    decodeAllRows decoder ret rowCount colTypes cache = go [] (LibPQ.Row 0)
      where
        go !acc !row
            | row == rowCount = pure (reverse acc)
            | otherwise = do
                let env = PgRowEnv ret row colTypes cache
                val <- runRowDecoder decoder env
                    (\e -> throwIO $ PipelineExecError $ T.encodeUtf8 e)
                    pure
                go (val : acc) (row + 1)

-- | Key for storing PgConn in the SqlBackend vault.
underlyingConnectionKey :: Vault.Key PgConn
underlyingConnectionKey = unsafePerformIO Vault.newKey
{-# NOINLINE underlyingConnectionKey #-}

-- | Access underlying PgConn, returning 'Nothing' if the 'SqlBackend'
-- provided isn't backed by this pipeline backend.
getPipelineConn
    :: (BackendCompatible SqlBackend backend) => backend -> Maybe PgConn
getPipelineConn = Vault.lookup underlyingConnectionKey <$> getConnVault

-------------------------------------------------------------------------------
-- PostgreSQLBackend / ReadBackend / WriteBackend
--
-- PostgreSQLBackend wraps SqlBackend.  ReadBackend and WriteBackend
-- are capability newtypes that mirror SqlReadBackend / SqlWriteBackend
-- but carry the UNNEST / = ANY optimised typeclass instances.
-------------------------------------------------------------------------------

-- | The underlying PostgreSQL backend.  Not used directly in user
-- signatures -- use @'ReadBackend' 'PostgreSQLBackend'@ or
-- @'WriteBackend' 'PostgreSQLBackend'@ to select read-only or
-- read-write capability.
newtype PostgreSQLBackend = PostgreSQLBackend { unPostgreSQLBackend :: SqlBackend }

-- | A read-only capability wrapper.  @ReadBackend PostgreSQLBackend@
-- provides 'PersistStoreRead', 'PersistQueryRead', and
-- 'PersistUniqueRead' instances but no write instances.
newtype ReadBackend backend = ReadBackend { unReadBackend :: backend }

-- | A read-write capability wrapper.  @WriteBackend PostgreSQLBackend@
-- provides all read instances plus 'PersistStoreWrite',
-- 'PersistQueryWrite', and 'PersistUniqueWrite' with UNNEST-based
-- columnar inserts.
newtype WriteBackend backend = WriteBackend { unWriteBackend :: backend }

-- | Lift a read-only action into a read-write context.
readToWrite
    :: (Monad m)
    => ReaderT (ReadBackend PostgreSQLBackend) m a
    -> ReaderT (WriteBackend PostgreSQLBackend) m a
readToWrite ma = do
    WriteBackend w <- ask
    lift $ runReaderT ma (ReadBackend w)

-- | Run a read-only action against a bare 'PostgreSQLBackend'.
readToUnknown
    :: (Monad m)
    => ReaderT (ReadBackend PostgreSQLBackend) m a
    -> ReaderT PostgreSQLBackend m a
readToUnknown ma = do
    unknown <- ask
    lift $ runReaderT ma (ReadBackend unknown)

-- | Run a read-write action against a bare 'PostgreSQLBackend'.
writeToUnknown
    :: (Monad m)
    => ReaderT (WriteBackend PostgreSQLBackend) m a
    -> ReaderT PostgreSQLBackend m a
writeToUnknown ma = do
    unknown <- ask
    lift $ runReaderT ma (WriteBackend unknown)

-- PostgreSQLBackend base instances

instance HasPersistBackend PostgreSQLBackend where
    type BaseBackend PostgreSQLBackend = SqlBackend
    persistBackend = unPostgreSQLBackend

instance BackendCompatible SqlBackend PostgreSQLBackend where
    projectBackend = unPostgreSQLBackend

instance PersistCore PostgreSQLBackend where
    newtype BackendKey PostgreSQLBackend = PostgreSQLBackendKey
        { unPostgreSQLBackendKey :: Int64 }
        deriving stock (Show, Read, Eq, Ord, Generic)
        deriving newtype
            ( Num, Integral, PersistField, PersistFieldSql
            , Real, Enum, Bounded
            , A.ToJSON, A.FromJSON
            )

-- ReadBackend instances

instance HasPersistBackend (ReadBackend PostgreSQLBackend) where
    type BaseBackend (ReadBackend PostgreSQLBackend) = SqlBackend
    persistBackend = unPostgreSQLBackend . unReadBackend

instance BackendCompatible SqlBackend (ReadBackend PostgreSQLBackend) where
    projectBackend = unPostgreSQLBackend . unReadBackend

instance PersistCore (ReadBackend PostgreSQLBackend) where
    newtype BackendKey (ReadBackend PostgreSQLBackend) = ReadPostgreSQLBackendKey
        { unReadPostgreSQLBackendKey :: Int64 }
        deriving stock (Show, Read, Eq, Ord, Generic)
        deriving newtype
            ( Num, Integral, PersistField, PersistFieldSql
            , Real, Enum, Bounded
            , A.ToJSON, A.FromJSON
            )

instance PersistStoreRead (ReadBackend PostgreSQLBackend) where
    get k = liftViaWrite $ pipelinedGet k
    getMany ks = withBaseBackend $ getMany ks

instance PersistQueryRead (ReadBackend PostgreSQLBackend) where
    count filts = liftViaWrite $ pipelinedCount filts
    exists filts = liftViaWrite $ pipelinedExists filts
    selectSourceRes filts opts = withBaseBackend $ selectSourceRes filts opts
    selectKeysRes filts opts = withBaseBackend $ selectKeysRes filts opts

instance PersistUniqueRead (ReadBackend PostgreSQLBackend) where
    getBy uniq = liftViaWrite $ pipelinedGetBy uniq
    existsBy uniq = withBaseBackend $ existsBy uniq

liftViaWrite
    :: MonadIO m
    => ReaderT (WriteBackend PostgreSQLBackend) IO a
    -> ReaderT (ReadBackend PostgreSQLBackend) m a
liftViaWrite action = do
    backend <- ask
    liftIO $ runReaderT action (WriteBackend $ unReadBackend backend)

-- WriteBackend instances (read + write, with UNNEST overrides)

instance HasPersistBackend (WriteBackend PostgreSQLBackend) where
    type BaseBackend (WriteBackend PostgreSQLBackend) = SqlBackend
    persistBackend = unPostgreSQLBackend . unWriteBackend

instance BackendCompatible SqlBackend (WriteBackend PostgreSQLBackend) where
    projectBackend = unPostgreSQLBackend . unWriteBackend

instance PersistCore (WriteBackend PostgreSQLBackend) where
    newtype BackendKey (WriteBackend PostgreSQLBackend) = WritePostgreSQLBackendKey
        { unWritePostgreSQLBackendKey :: Int64 }
        deriving stock (Show, Read, Eq, Ord, Generic)
        deriving newtype
            ( Num, Integral, PersistField, PersistFieldSql
            , Real, Enum, Bounded
            , A.ToJSON, A.FromJSON
            )

instance PersistStoreRead (WriteBackend PostgreSQLBackend) where
    get = pipelinedGet
    getMany ks = withBaseBackend $ getMany ks

instance PersistStoreWrite (WriteBackend PostgreSQLBackend) where
    insert = pipelinedInsert
    insert_ v = withBaseBackend $ insert_ v
    insertMany vs = withBaseBackend $ insertMany vs
    insertKey k v = withBaseBackend $ insertKey k v
    insertEntityMany vs = withBaseBackend $ insertEntityMany vs
    repsert k v = withBaseBackend $ repsert k v
    replace k v = withBaseBackend $ replace k v
    delete k = withBaseBackend $ delete k
    update k upds = withBaseBackend $ update k upds

    insertMany_ [] = return ()
    insertMany_ records = do
        let t = entityDef records
            (sql, params) = insertMany_Hook t (map Util.mkInsertValues records)
        rawExecute sql params

    repsertMany [] = return ()
    repsertMany krsDups = do
        let krs = nubBy ((==) `on` fst) (reverse krsDups)
            t = entityDef (map snd krs)
            toVals (k, r) =
                case entityPrimary t of
                    Nothing -> keyToValues k <> Util.mkInsertValues r
                    Just _ -> Util.mkInsertValues r
            (sql, params) = repsertManyHook t (map toVals krs)
        rawExecute sql params

instance PersistQueryRead (WriteBackend PostgreSQLBackend) where
    count = pipelinedCount
    exists = pipelinedExists
    selectSourceRes filts opts = withBaseBackend $ selectSourceRes filts opts
    selectKeysRes filts opts = withBaseBackend $ selectKeysRes filts opts

instance PersistQueryWrite (WriteBackend PostgreSQLBackend) where
    deleteWhere filts = withBaseBackend $ deleteWhere filts
    updateWhere filts upds = withBaseBackend $ updateWhere filts upds

instance PersistUniqueRead (WriteBackend PostgreSQLBackend) where
    getBy = pipelinedGetBy
    existsBy uniq = withBaseBackend $ existsBy uniq

instance PersistUniqueWrite (WriteBackend PostgreSQLBackend) where
    deleteBy uniq = withBaseBackend $ deleteBy uniq
    upsertBy uniqueKey record updates = pipelinedUpsertBy uniqueKey record updates

    putMany [] = return ()
    putMany rsD@(r:_) = do
        let uKeys = persistUniqueKeys r
        case uKeys of
            [] -> insertMany_ rsD
            _ -> do
                let rs = nubBy ((==) `on` persistUniqueKeyValues) (reverse rsD)
                    t = entityDef rs
                    toVals rv = map toPersistValue (toPersistFields rv)
                    (sql, params) = putManyHook t (map toVals rs)
                rawExecute sql params

---------------------------------------------------------------------------
-- Hedis-style automatic pipelining primitives
---------------------------------------------------------------------------

-- | Send a SQL query into the pipeline buffer and pop a lazy reply.
-- Does NOT flush or read -- the IO happens when the returned
-- 'LibPQ.Result' thunk is forced.
--
-- Appends to 'pgPending' so commit\/rollback forces the result even
-- if the caller discards the lazy thunk.  Also returns the thunk
-- to the caller for lazy decoding.
pipelinedSend :: PgConn -> Text -> [PersistValue] -> IO LibPQ.Result
pipelinedSend pc sql vals = do
    let (rewrittenSQL, remainingVals) = inlineAndRewrite (T.encodeUtf8 sql) vals
        params = map encodePersistValue remainingVals
    ok <- pgSendQueryParams pc rewrittenSQL params LibPQ.Binary
    unless ok $ do
        merr <- LibPQ.errorMessage (pgConn pc)
        throwIO $ PipelineExecError (fromMaybe "sendQueryParams failed" merr)
    lazyReply <- pgRecvResult pc
    modifyIORef (pgPending pc) (lazyReply :)
    return lazyReply

-- | Decode all rows from a lazy 'LibPQ.Result' into @[[PersistValue]]@
-- and free the result (early free for better memory).  Double-free is
-- safe since 'LibPQ.Result' is a 'ForeignPtr'.  The entire decode+free
-- happens inside 'unsafeInterleaveIO', so calling this returns a lazy
-- thunk.
pipelinedDecodeRows :: LibPQ.Result -> IO [[PersistValue]]
pipelinedDecodeRows lazyReply = unsafeInterleaveIO $ do
    st <- LibPQ.resultStatus lazyReply
    case st of
        LibPQ.TuplesOk -> do
            rowCount <- LibPQ.ntuples lazyReply
            cols <- LibPQ.nfields lazyReply
            oids <- ireplicateM cols $ \col -> do
                oid <- LibPQ.ftype lazyReply col
                return (col, oid)
            rows <- forM [LibPQ.Row 0 .. rowCount - 1] $ \row ->
                forM oids $ \(col, oid) -> do
                    mbs <- LibPQ.getvalue' lazyReply row col
                    case decodePersistValue oid mbs of
                        Left err -> throwIO $ PersistMarshalError err
                        Right val -> return val
            LibPQ.unsafeFreeResult lazyReply
            return rows
        LibPQ.CommandOk -> do
            LibPQ.unsafeFreeResult lazyReply
            return []
        _ -> do
            merr <- LibPQ.resultErrorMessage lazyReply
            LibPQ.unsafeFreeResult lazyReply
            throwIO $ PipelineExecError
                (fromMaybe "pipelined query error" merr)

-- | Run a query through the pipeline and return decoded rows lazily.
-- Combines 'pipelinedSend' + 'pipelinedDecodeRows'.
pipelinedQuery :: PgConn -> Text -> [PersistValue] -> IO [[PersistValue]]
pipelinedQuery pc sql vals = pipelinedSend pc sql vals >>= pipelinedDecodeRows

-- | Decode a single entity from a lazy reply, returning lazily.
pipelinedDecodeEntity
    :: PersistEntity record
    => EntityDef -> LibPQ.Result -> IO (Maybe record)
pipelinedDecodeEntity t lazyReply = unsafeInterleaveIO $ do
    rows <- pipelinedDecodeRows lazyReply
    case rows of
        [] -> return Nothing
        (vals:_) -> case Util.parseEntityValues t vals of
            Left err -> throwIO $ PersistMarshalError err
            Right entity -> return (Just (entityVal entity))

-- | Decode the first column of the first row as Int64, returning lazily.
pipelinedDecodeInt64 :: LibPQ.Result -> IO (Maybe Int64)
pipelinedDecodeInt64 lazyReply = unsafeInterleaveIO $ do
    rows <- pipelinedDecodeRows lazyReply
    case rows of
        ([PersistInt64 n]:_) -> return (Just n)
        _ -> return Nothing

-- | Decode the first column of the first row as Bool, returning lazily.
pipelinedDecodeBool :: LibPQ.Result -> IO (Maybe Bool)
pipelinedDecodeBool lazyReply = unsafeInterleaveIO $ do
    rows <- pipelinedDecodeRows lazyReply
    case rows of
        ([PersistBool b]:_) -> return (Just b)
        _ -> return Nothing

-- | Decode a key from the first row (RETURNING), returning lazily.
pipelinedDecodeKey
    :: PersistEntity record
    => LibPQ.Result -> IO (Key record)
pipelinedDecodeKey lazyReply = unsafeInterleaveIO $ do
    rows <- pipelinedDecodeRows lazyReply
    case rows of
        ([PersistInt64 i]:_) -> case keyFromValues [PersistInt64 i] of
            Left err -> throwIO $ PersistMarshalError err
            Right k -> return k
        (vals:_) -> case keyFromValues vals of
            Left err -> throwIO $ PersistMarshalError err
            Right k -> return k
        _ -> throwIO $ PersistMarshalError "pipelinedDecodeKey: no key returned"

-- | Get the 'PgConn' and 'SqlBackend' from a backend.
-- Does NOT drain pending results -- callers that need prior writes
-- to be visible should call 'drainPending' themselves.
withPipelineConn
    :: (BackendCompatible SqlBackend backend, MonadIO m)
    => backend
    -> (PgConn -> SqlBackend -> IO a)
    -> m a
withPipelineConn backend f = liftIO $ do
    let conn = projectBackend backend :: SqlBackend
    case Vault.lookup underlyingConnectionKey (connVault conn) of
        Nothing -> fail "persistent-postgresql-ng: no PgConn"
        Just pc -> f pc conn

---------------------------------------------------------------------------
-- Hedis-style pipelined operations
---------------------------------------------------------------------------

pipelinedGet
    :: forall record m
     . ( PersistEntity record
       , PersistEntityBackend record ~ SqlBackend
       , MonadIO m
       )
    => Key record
    -> ReaderT (WriteBackend PostgreSQLBackend) m (Maybe record)
pipelinedGet k = do
    backend <- ask
    withPipelineConn backend $ \pc conn -> do
        let t = entityDef (dummyFromKey k)
            escTbl = Database.Persist.SqlBackend.Internal.connEscapeTableName conn
            cols = T.intercalate ","
                 $ Foldable.toList
                 $ Util.keyAndEntityColumnNames t conn
            wher = T.intercalate " AND "
                 $ Foldable.toList
                 $ fmap (<> "=? ")
                 $ Util.dbIdColumns conn t
            sql = T.concat
                [ "SELECT ", cols, " FROM ", escTbl t, " WHERE ", wher ]
        lazyReply <- pipelinedSend pc sql (keyToValues k)
        pipelinedDecodeEntity t lazyReply
  where
    dummyFromKey :: Key record -> Maybe record
    dummyFromKey _ = Nothing

pipelinedGetBy
    :: forall record m
     . ( PersistEntity record
       , PersistEntityBackend record ~ SqlBackend
       , MonadIO m
       )
    => Unique record
    -> ReaderT (WriteBackend PostgreSQLBackend) m (Maybe (Entity record))
pipelinedGetBy uniq = do
    backend <- ask
    withPipelineConn backend $ \pc conn -> do
        let t = entityDef (Nothing :: Maybe record)
            escTbl = Database.Persist.SqlBackend.Internal.connEscapeTableName conn
            escFld = Database.Persist.SqlBackend.Internal.connEscapeFieldName conn
            cols = T.intercalate ","
                 $ Foldable.toList
                 $ Util.keyAndEntityColumnNames t conn
            uniqs = persistUniqueToFieldNames uniq
            wher = T.intercalate " AND "
                 $ Foldable.toList
                 $ fmap (\(_, n) -> escFld n <> "=?") uniqs
            sql = T.concat
                [ "SELECT ", cols, " FROM ", escTbl t, " WHERE ", wher ]
            vals = persistUniqueToValues uniq
        lazyReply <- pipelinedSend pc sql vals
        unsafeInterleaveIO $ do
            rows <- pipelinedDecodeRows lazyReply
            case rows of
                [] -> return Nothing
                (v:_) -> case Util.parseEntityValues t v of
                    Left err -> throwIO $ PersistMarshalError err
                    Right entity -> return (Just entity)

pipelinedInsert
    :: forall record m
     . ( PersistEntity record
       , PersistEntityBackend record ~ SqlBackend
       , SafeToInsert record
       , MonadIO m
       )
    => record
    -> ReaderT (WriteBackend PostgreSQLBackend) m (Key record)
pipelinedInsert record = do
    backend <- ask
    withPipelineConn backend $ \pc conn -> do
        let vals = Util.mkInsertValues record
        case Database.Persist.SqlBackend.Internal.connInsertSql conn (entityDef (Just record)) vals of
            ISRSingle sql -> pipelinedSend pc sql vals >>= pipelinedDecodeKey
            ISRSingleCustom sql params -> pipelinedSend pc sql params >>= pipelinedDecodeKey
            _ -> runReaderT (withBaseBackend $ insert record) backend

pipelinedCount
    :: forall record m
     . ( PersistEntity record
       , PersistEntityBackend record ~ SqlBackend
       , MonadIO m
       )
    => [Filter record]
    -> ReaderT (WriteBackend PostgreSQLBackend) m Int
pipelinedCount filts = do
    backend <- ask
    withPipelineConn backend $ \pc conn -> do
        let t = entityDef (Nothing :: Maybe record)
            escTbl = Database.Persist.SqlBackend.Internal.connEscapeTableName conn
            (wher, vals) = if null filts
                then ("", [])
                else filterClauseWithVals (Just PrefixTableName) conn filts
            sql = T.concat
                [ "SELECT COUNT(*) FROM ", escTbl t, wher ]
        lazyReply <- pipelinedSend pc sql vals
        mn <- pipelinedDecodeInt64 lazyReply
        return $ maybe 0 fromIntegral mn

pipelinedExists
    :: forall record m
     . ( PersistEntity record
       , PersistEntityBackend record ~ SqlBackend
       , MonadIO m
       )
    => [Filter record]
    -> ReaderT (WriteBackend PostgreSQLBackend) m Bool
pipelinedExists filts = do
    backend <- ask
    withPipelineConn backend $ \pc conn -> do
        let t = entityDef (Nothing :: Maybe record)
            escTbl = Database.Persist.SqlBackend.Internal.connEscapeTableName conn
            (wher, vals) = if null filts
                then ("", [])
                else filterClauseWithVals (Just PrefixTableName) conn filts
            sql = T.concat
                [ "SELECT EXISTS(SELECT 1 FROM ", escTbl t, wher, ")" ]
        lazyReply <- pipelinedSend pc sql vals
        mb <- pipelinedDecodeBool lazyReply
        return $ maybe False id mb

pipelinedUpsertBy
    :: forall record m
     . ( PersistEntity record
       , PersistEntityBackend record ~ SqlBackend
       , SafeToInsert record
       , MonadIO m
       )
    => Unique record
    -> record
    -> [Update record]
    -> ReaderT (WriteBackend PostgreSQLBackend) m (Entity record)
pipelinedUpsertBy uniqueKey record updates = do
    backend <- ask
    case updates of
        [] -> withBaseBackend $ upsertBy uniqueKey record updates
        _ -> withPipelineConn backend $ \pc conn -> do
            let escFld = Database.Persist.SqlBackend.Internal.connEscapeFieldName conn
                escTbl = Database.Persist.SqlBackend.Internal.connEscapeTableName conn
                t = entityDef (Just record)
                refCol n = T.concat [escTbl t, ".", n]
                mkUpd = Util.mkUpdateText' escFld refCol
            case Database.Persist.SqlBackend.Internal.connUpsertSql conn of
                Just upsertSqlFn -> do
                    let upds = T.intercalate "," $ map mkUpd updates
                        rawSql_ = upsertSqlFn t (persistUniqueToFieldNames uniqueKey) upds
                        colList = T.intercalate ","
                                $ Foldable.toList
                                $ Util.keyAndEntityColumnNames t conn
                        sql = T.replace "??" colList rawSql_
                        vals = map toPersistValue (toPersistFields record)
                            ++ map Util.updatePersistValue updates
                            ++ concatMap persistUniqueToValues [uniqueKey]
                    lazyReply <- pipelinedSend pc sql vals
                    unsafeInterleaveIO $ do
                        rows <- pipelinedDecodeRows lazyReply
                        case rows of
                            (v:_) -> case Util.parseEntityValues t v of
                                Left err -> throwIO $ PersistMarshalError err
                                Right entity -> return entity
                            [] -> throwIO $ PersistMarshalError "pipelinedUpsertBy: no rows returned"
                Nothing -> runReaderT (withBaseBackend $ upsertBy uniqueKey record updates) backend

-- | Prepare a statement. Rewrites @?@ placeholders to @$1, $2, ...@
-- and handles 'PersistLiteral_ Unescaped' values by inlining them
-- into the SQL text.
prepare' :: PgConn -> Text -> IO Statement
prepare' pc sql = do
    return
        Statement
            { stmtFinalize = return ()
            , stmtReset = return ()
            , stmtExecute = execute' pc sqlBS
            , stmtQuery = withStmt' pc sqlBS
            }
  where
    sqlBS = T.encodeUtf8 sql

-- | Inline 'PersistLiteral_ Unescaped' values into the SQL text,
-- removing them from the parameter list. Then rewrite remaining @?@
-- placeholders to @$1, $2, ...@.
inlineAndRewrite
    :: ByteString
    -> [PersistValue]
    -> (ByteString, [PersistValue])
inlineAndRewrite sql vals
    | any isUnescaped vals =
        let (sql1, vals1) = inlineUnescaped sql vals
        in collapseAndRewrite sql1 vals1
    | otherwise = collapseAndRewrite sql vals
  where
    isUnescaped (PersistLiteral_ Unescaped _) = True
    isUnescaped _ = False

-- | Fused IN-clause collapsing and @?@ → @$N@ placeholder rewriting in a
-- single pass using a 'BB.Builder'. Combines the work of 'collapseInClauses'
-- and 'rewritePlaceholders' to avoid an intermediate 'ByteString' allocation.
collapseAndRewrite :: ByteString -> [PersistValue] -> (ByteString, [PersistValue])
collapseAndRewrite sql params =
    let (builder, _n, keptParams) = go sql params 0 mempty []
    in (LBS.toStrict (BB.toLazyByteString builder), reverse keptParams)
  where
    go :: ByteString -> [PersistValue] -> Int -> BB.Builder -> [PersistValue]
       -> (BB.Builder, Int, [PersistValue])
    go !bs ps !n !acc keep
        | B8.null bs = (acc, n, keep)
        | otherwise =
            let c = B8.head bs
                rest = B8.tail bs
            in case c of
                '\'' -> let (lit, after) = skipStringLiteral rest
                        in go after ps n (acc <> BB.char8 '\'' <> BB.byteString lit) keep

                '"'  -> let (ident, after) = skipQuotedIdent rest
                        in go after ps n (acc <> BB.char8 '"' <> BB.byteString ident) keep

                '-'  | not (B8.null rest) && B8.head rest == '-' ->
                        let (comment, after) = B8.break (== '\n') rest
                        in go after ps n (acc <> BB.char8 '-' <> BB.byteString comment) keep

                '/'  | not (B8.null rest) && B8.head rest == '*' ->
                        let (comment, after) = skipBlockComment (B8.tail rest) 1
                        in go after ps n (acc <> BB.byteString "/*" <> BB.byteString comment) keep

                -- ?? → literal ?
                '?'  | not (B8.null rest) && B8.head rest == '?' ->
                        go (B8.tail rest) ps n (acc <> BB.char8 '?') keep

                -- ? → $N
                '?'  -> case ps of
                            [] -> go rest [] n (acc <> BB.char8 '?') keep
                            (p : ps') ->
                                let n' = n + 1
                                in go rest ps' n' (acc <> BB.char8 '$' <> BB.intDec n') (p : keep)

                _ | matchesIn bs ->
                        tryCollapseIn bs ps n acc keep
                  | matchesNotIn bs ->
                        tryCollapseNotIn bs ps n acc keep
                  | otherwise ->
                        go rest ps n (acc <> BB.char8 c) keep

    tryCollapseIn bs ps n acc keep =
        let afterIn = B8.drop 5 bs
            (nQMarks, afterParens) = countQMarks afterIn
        in if nQMarks >= 2
            then let (collapsed, remaining) = splitAt nQMarks ps
                     n' = n + 1
                 in go afterParens remaining n'
                      (acc <> BB.byteString " = ANY(" <> BB.char8 '$' <> BB.intDec n' <> BB.char8 ')')
                      (PersistArray collapsed : keep)
            else go (B8.tail bs) ps n (acc <> BB.char8 (B8.head bs)) keep

    tryCollapseNotIn bs ps n acc keep =
        let afterNotIn = B8.drop 9 bs
            (nQMarks, afterParens) = countQMarks afterNotIn
        in if nQMarks >= 2
            then let (collapsed, remaining) = splitAt nQMarks ps
                     n' = n + 1
                 in go afterParens remaining n'
                      (acc <> BB.byteString " <> ALL(" <> BB.char8 '$' <> BB.intDec n' <> BB.char8 ')')
                      (PersistArray collapsed : keep)
            else go (B8.tail bs) ps n (acc <> BB.char8 (B8.head bs)) keep

-- IN-clause detection helpers, shared by collapseInClauses and collapseAndRewrite.

-- | Check if current position matches @\" IN (\"@ (case-insensitive).
matchesIn :: ByteString -> Bool
matchesIn bs =
    B8.length bs >= 5
    && isSqlSpace (B8.index bs 0)
    && (B8.index bs 1 == 'I' || B8.index bs 1 == 'i')
    && (B8.index bs 2 == 'N' || B8.index bs 2 == 'n')
    && B8.index bs 3 == ' '
    && B8.index bs 4 == '('

-- | Check if current position matches @\" NOT IN (\"@ (case-insensitive).
matchesNotIn :: ByteString -> Bool
matchesNotIn bs =
    B8.length bs >= 9
    && isSqlSpace (B8.index bs 0)
    && (B8.index bs 1 == 'N' || B8.index bs 1 == 'n')
    && (B8.index bs 2 == 'O' || B8.index bs 2 == 'o')
    && (B8.index bs 3 == 'T' || B8.index bs 3 == 't')
    && B8.index bs 4 == ' '
    && (B8.index bs 5 == 'I' || B8.index bs 5 == 'i')
    && (B8.index bs 6 == 'N' || B8.index bs 6 == 'n')
    && B8.index bs 7 == ' '
    && B8.index bs 8 == '('

-- | SQL whitespace: space, newline, carriage return, tab.
isSqlSpace :: Char -> Bool
isSqlSpace w = w == ' ' || w == '\n' || w == '\r' || w == '\t'
{-# INLINE isSqlSpace #-}

-- | Count consecutive @?@ marks separated by commas (with optional whitespace)
-- inside parentheses. Input starts after the opening @(@.
-- Returns @(count, rest after closing paren)@.
-- Returns @(0, original input)@ to abort collapsing on unexpected content.
countQMarks :: ByteString -> (Int, ByteString)
countQMarks = countLoop 0
  where
    countLoop !n bs0
        | B8.null bs0 = (n, bs0)
        | otherwise =
            let bs = B8.dropWhile isSqlSpace bs0
            in if B8.null bs
                then (n, bs)
                else case B8.head bs of
                    '?'
                        | not (B8.null (B8.tail bs)) && B8.head (B8.tail bs) == '?' ->
                            -- ?? is a literal ?, not a param -- abort collapsing
                            (0, bs0)
                        | otherwise ->
                            let bs' = B8.tail bs
                                bs'' = B8.dropWhile isSqlSpace bs'
                            in if B8.null bs''
                                then (n + 1, bs'')
                                else case B8.head bs'' of
                                    ',' -> countLoop (n + 1) (B8.tail bs'')
                                    ')' -> (n + 1, B8.tail bs'')
                                    _   -> (0, bs0)  -- unexpected char, abort
                    ')' -> (n, B8.tail bs)  -- empty parens or trailing
                    _   -> (0, bs0)  -- unexpected char, abort

-- | Rewrite @IN (?,?,?)@ to @= ANY(?)@ and @NOT IN (?,?,?)@ to
-- @<> ALL(?)@, collapsing multiple individual parameters into a single
-- 'PersistList' parameter. This reduces the number of bind parameters
-- sent to PostgreSQL when 'PersistList' is encoded as a native array.
--
-- Only collapses when there are 2 or more @?@ placeholders in the
-- IN clause. Single-element @IN (?)@ is left unchanged.
collapseInClauses :: ByteString -> [PersistValue] -> (ByteString, [PersistValue])
collapseInClauses sql params =
    let (builder, keptParams) = go sql params mempty []
    in (LBS.toStrict (BB.toLazyByteString builder), reverse keptParams)
  where
    go :: ByteString -> [PersistValue] -> BB.Builder -> [PersistValue]
       -> (BB.Builder, [PersistValue])
    go !bs ps !acc keep
        | B8.null bs = (acc, keep)
        | otherwise =
            let c = B8.head bs
                rest = B8.tail bs
            in case c of
                -- String literal: copy through (don't match IN inside strings)
                '\'' -> let (lit, after) = skipStringLiteral rest
                        in go after ps (acc <> BB.char8 '\'' <> BB.byteString lit) keep

                -- Quoted identifier: copy through
                '"'  -> let (ident, after) = skipQuotedIdent rest
                        in go after ps (acc <> BB.char8 '"' <> BB.byteString ident) keep

                -- Line comment
                '-'  | not (B8.null rest) && B8.head rest == '-' ->
                        let (comment, after) = B8.break (== '\n') rest
                        in go after ps (acc <> BB.char8 '-' <> BB.byteString comment) keep

                -- Block comment
                '/'  | not (B8.null rest) && B8.head rest == '*' ->
                        let (comment, after) = skipBlockComment (B8.tail rest) 1
                        in go after ps (acc <> BB.byteString "/*" <> BB.byteString comment) keep

                -- ?? -> literal ?, not a parameter
                '?'  | not (B8.null rest) && B8.head rest == '?' ->
                        go (B8.tail rest) ps (acc <> BB.byteString "??") keep

                -- ? -> regular parameter, just pass through
                '?'  -> case ps of
                            [] -> go rest [] (acc <> BB.char8 '?') keep
                            (p : ps') -> go rest ps' (acc <> BB.char8 '?') (p : keep)

                -- Check for IN/NOT IN pattern
                _ | matchesIn bs ->
                        tryCollapseIn bs ps acc keep
                  | matchesNotIn bs ->
                        tryCollapseNotIn bs ps acc keep
                  | otherwise ->
                        go rest ps (acc <> BB.char8 c) keep

    tryCollapseIn bs ps acc keep =
        let afterIn = B8.drop 5 bs  -- skip " IN ("
            (nQMarks, afterParens) = countQMarks afterIn
        in if nQMarks >= 2
            then let (collapsed, remaining) = splitAt nQMarks ps
                 in go afterParens remaining (acc <> BB.byteString " = ANY(?)") (PersistArray collapsed : keep)
            else go (B8.tail bs) ps (acc <> BB.char8 (B8.head bs)) keep

    tryCollapseNotIn bs ps acc keep =
        let afterNotIn = B8.drop 9 bs  -- skip " NOT IN ("
            (nQMarks, afterParens) = countQMarks afterNotIn
        in if nQMarks >= 2
            then let (collapsed, remaining) = splitAt nQMarks ps
                 in go afterParens remaining (acc <> BB.byteString " <> ALL(?)") (PersistArray collapsed : keep)
            else go (B8.tail bs) ps (acc <> BB.char8 (B8.head bs)) keep

-- | Scan the SQL for @?@ placeholders and the parameter list for
-- 'PersistLiteral_ Unescaped' values. When a @?@ corresponds to an
-- Unescaped value, inline the literal bytes directly into the SQL text.
-- Non-Unescaped values are kept in the output parameter list.
--
-- This handles @??@ (literal @?@ for column expansion) by passing it
-- through without consuming a parameter.
--
-- Correctly skips string literals, quoted identifiers, line comments,
-- and block comments.
inlineUnescaped :: ByteString -> [PersistValue] -> (ByteString, [PersistValue])
inlineUnescaped sql vals =
    let (builder, keptParams) = go sql vals mempty []
    in (LBS.toStrict (BB.toLazyByteString builder), reverse keptParams)
  where
    go :: ByteString -> [PersistValue] -> BB.Builder -> [PersistValue]
       -> (BB.Builder, [PersistValue])
    go bs params !acc keepParams
        | B8.null bs = (acc, keepParams)
        | otherwise =
            let c = B8.head bs
                rest = B8.tail bs
            in case c of
                -- String literal: copy through (properly handles '' escapes)
                '\'' ->
                    let (lit, after) = skipStringLiteral rest
                    in go after params (acc <> BB.char8 '\'' <> BB.byteString lit) keepParams

                -- Quoted identifier: copy through (properly handles "" escapes)
                '"' ->
                    let (ident, after) = skipQuotedIdent rest
                    in go after params (acc <> BB.char8 '"' <> BB.byteString ident) keepParams

                -- Line comment: copy through
                '-' | not (B8.null rest) && B8.head rest == '-' ->
                    let (comment, after) = B8.break (== '\n') rest
                    in go after params (acc <> BB.char8 '-' <> BB.byteString comment) keepParams

                -- Block comment: copy through
                '/' | not (B8.null rest) && B8.head rest == '*' ->
                    let (comment, after) = skipBlockComment (B8.tail rest) 1
                    in go after params (acc <> BB.byteString "/*" <> BB.byteString comment) keepParams

                -- Placeholder
                '?' ->
                    -- ?? -> literal ?
                    if not (B8.null rest) && B8.head rest == '?'
                        then go (B8.tail rest) params (acc <> BB.byteString "??") keepParams
                        -- ? -> check if param is Unescaped
                        else case params of
                            [] -> go rest [] (acc <> BB.char8 '?') keepParams
                            (PersistLiteral_ Unescaped literal : ps) ->
                                go rest ps (acc <> BB.byteString literal) keepParams
                            (p : ps) ->
                                go rest ps (acc <> BB.char8 '?') (p : keepParams)

                _ -> go rest params (acc <> BB.char8 c) keepParams

-- Pipeline helpers
-- These functions implement the libpq pipeline result protocol:
-- Each query result: getResult → Just result, then getResult → Nothing (separator).
-- PipelineSync result: getResult → Just PipelineSync (no NULL terminator).

-- | Drain one result from the pipeline via the lazy reply stream.
-- Pops and forces one element, frees the PGresult.
-- Returns @Just errorMsg@ on FatalError, @Nothing@ otherwise.
drainOneResult :: PgConn -> IO (Maybe ByteString)
drainOneResult pc = do
    ret <- pgRecvResult pc  -- pop lazy thunk
    -- Force the thunk (triggers flush+read if needed)
    st <- LibPQ.resultStatus ret
    err <- case st of
        LibPQ.FatalError -> do
            merr <- LibPQ.resultErrorMessage ret
            return (Just (fromMaybe "unknown error" merr))
        _ -> return Nothing
    LibPQ.unsafeFreeResult ret
    return err

-- | Read one query result from the pipeline via the lazy reply stream.
-- Pops and forces one element. Returns the Result (caller must free).
-- Throws on error status.
readOneQueryResult :: PgConn -> IO LibPQ.Result
readOneQueryResult pc = do
    ret <- pgRecvResult pc  -- pop lazy thunk
    -- Force the thunk
    st <- LibPQ.resultStatus ret
    case st of
        LibPQ.CommandOk -> return ret
        LibPQ.TuplesOk  -> return ret
        _ -> do
            merr <- LibPQ.resultErrorMessage ret
            LibPQ.unsafeFreeResult ret
            syncPipeline pc
            throwIO $ PipelineExecError (fromMaybe "query error in pipeline" merr)

-- | Drain N pending results, collecting error messages. Does NOT throw.
drainNResults :: PgConn -> Int -> IO [ByteString]
drainNResults pc n = do
    errs <- replicateM n (drainOneResult pc)
    return [e | Just e <- errs]

-- | Read a PipelineSync result. No NULL terminator follows it.
drainSyncResult :: PgConn -> IO ()
drainSyncResult pc = do
    mret <- pgGetResult pc
    case mret of
        Nothing -> throwIO $ PipelineModeError "expected PipelineSync, got NULL"
        Just ret -> do
            st <- LibPQ.resultStatus ret
            LibPQ.unsafeFreeResult ret
            case st of
                LibPQ.PipelineSync -> return ()
                _ -> throwIO $ PipelineModeError $
                    "expected PipelineSync, got " ++ show st

-- | Drain everything (results and NULL separators) until PipelineSync.
-- Ignores all errors. Used by 'connRollback' and 'closePgConn'.
drainToSync :: PgConn -> IO ()
drainToSync pc = do
    mret <- pgGetResult pc
    case mret of
        Nothing -> drainToSync pc  -- NULL separator between results, keep reading
        Just ret -> do
            st <- LibPQ.resultStatus ret
            LibPQ.unsafeFreeResult ret
            case st of
                LibPQ.PipelineSync -> return ()
                _ -> drainToSync pc

-- | Send a pipeline sync and drain to the sync point, clearing any
-- aborted-pipeline state.  Best-effort: if the sync itself fails to
-- send we silently continue (the subsequent throw is more important).
syncPipeline :: PgConn -> IO ()
syncPipeline pc = do
    ok <- pgPipelineSync pc
    when ok $ drainToSync pc

-- | Drain all pending fire-and-forget results. Throws if any failed.
-- Used by 'withStmt'' before sending a query that needs results.
--
-- On error, a 'pipelineSync' is issued and drained before throwing so
-- that the pipeline is left in a clean (non-aborted) state.  This
-- allows callers who catch 'PipelineExecError' to continue issuing
-- commands (e.g. @ROLLBACK TO SAVEPOINT@) without hitting
-- @PGRES_PIPELINE_ABORTED@.
-- | Drain all pending results (both fire-and-forget and lazy reads).
-- Forces each thunk (triggering flush+read via the lazy stream cascade),
-- checks for errors, and frees the PGresult.  Double-free is safe:
-- 'LibPQ.Result' is a 'ForeignPtr', so 'unsafeFreeResult' is idempotent.
-- If the caller's decode thunk already freed the result, this is a no-op.
drainPending :: PgConn -> IO ()
drainPending pc = do
    pending <- atomicModifyIORef (pgPending pc) (\ps -> ([], ps))
    case pending of
        [] -> return ()
        _  -> do
            _ <- pgSendFlushRequest pc
            pgFlush pc
            errors <- forM (reverse pending) $ \ret -> do
                st <- LibPQ.resultStatus ret
                err <- case st of
                    LibPQ.FatalError -> do
                        merr <- LibPQ.resultErrorMessage ret
                        return (Just (fromMaybe "unknown error" merr))
                    _ -> return Nothing
                LibPQ.unsafeFreeResult ret
                return err
            case [e | Just e <- errors] of
                (e:_) -> do
                    syncPipeline pc
                    throwIO $ PipelineExecError e
                [] -> return ()

-- | Execute a statement in pipeline mode (fire-and-forget).
-- Sends the query, pops a lazy reply from the stream, and appends
-- it to 'pgPending'.  The result is forced at the next drain point
-- (read operation, commit, or rollback).
execute' :: PgConn -> ByteString -> [PersistValue] -> IO Int64
execute' pc sql vals = do
    let (rewrittenSQL, remainingVals) = inlineAndRewrite sql vals
        params = map encodePersistValue remainingVals
    ok <- pgSendQueryParams pc rewrittenSQL params LibPQ.Binary
    unless ok $ do
        merr <- LibPQ.errorMessage (pgConn pc)
        throwIO $ PipelineExecError (fromMaybe "sendQueryParams failed" merr)
    lazyReply <- pgRecvResult pc
    modifyIORef (pgPending pc) (lazyReply :)
    return 0

-- | Execute a query in pipeline mode and stream the results as a conduit.
-- First drains all pending fire-and-forget results, then sends the query
-- and reads its result.
--
-- The fetch strategy depends on 'pgFetchMode':
--
-- * 'FetchAll' (default): reads the entire result into one @PGresult@
--   before yielding any rows.  Memory = O(result set).
--
-- * 'FetchSingleRow': activates @PQsetSingleRowMode@ so that each
--   @PGresult@ contains exactly one row.  The conduit fetches, yields,
--   and frees one @PGresult@ at a time.  Memory = O(1 row).
--
-- * 'FetchChunked N': activates @PQsetChunkedRowsMode(N)@ (PG17+) so
--   that each @PGresult@ contains up to N rows.  Same streaming
--   discipline as single-row mode but with lower per-row allocation
--   overhead.  Memory = O(N rows).
withStmt'
    :: (MonadIO m)
    => PgConn
    -> ByteString
    -> [PersistValue]
    -> Acquire (ConduitM () [PersistValue] m ())
withStmt' pc sql vals =
    case pgFetchMode pc of
        FetchAll         -> withStmtDefault pc sql vals
        FetchSingleRow   -> withStmtStreaming pc sql vals
        FetchChunked _   -> withStmtStreaming pc sql vals

-------------------------------------------------------------------------------
-- Default (FetchAll): entire result in one PGresult
-------------------------------------------------------------------------------

-- | Default fetch: read entire result into memory, then stream rows from it.
withStmtDefault
    :: (MonadIO m)
    => PgConn
    -> ByteString
    -> [PersistValue]
    -> Acquire (ConduitM () [PersistValue] m ())
withStmtDefault pc sql vals =
    pull `fmap` mkAcquire openS closeS
  where
    openS = do
        drainPending pc
        let (rewrittenSQL, remainingVals) = inlineAndRewrite sql vals
            params = map encodePersistValue remainingVals
        ok <- pgSendQueryParams pc rewrittenSQL params LibPQ.Binary
        unless ok $ do
            merr <- LibPQ.errorMessage (pgConn pc)
            throwIO $ PipelineExecError (fromMaybe "sendQueryParams failed" merr)
        -- readOneQueryResult pops from the lazy reply stream.
        -- The stream thunk handles flush+read internally.
        ret <- readOneQueryResult pc
        cols <- LibPQ.nfields ret
        oids <- ireplicateM cols $ \col -> do
            oid <- LibPQ.ftype ret col
            return (col, oid)
        rowCount <- LibPQ.ntuples ret
        return (ret, rowCount, oids)

    closeS (ret, _, _) = LibPQ.unsafeFreeResult ret

    pull (ret, rowCount, oids) = go (LibPQ.Row 0)
      where
        go !row
            | row == rowCount = return ()
            | otherwise = do
                vals' <- liftIO $ forM oids $ \(col, oid) -> do
                    mbs <- LibPQ.getvalue' ret row col
                    case decodePersistValue oid mbs of
                        Left err -> fail $ "decodePersistValue: " ++ T.unpack err
                        Right val -> return val
                yield vals'
                go (row + 1)

-------------------------------------------------------------------------------
-- Streaming (FetchSingleRow / FetchChunked): incremental PGresult fetching
-------------------------------------------------------------------------------

-- | Streaming fetch: the conduit drives libpq I/O, fetching one small
-- @PGresult@ at a time, yielding its rows, freeing it, then fetching the
-- next.  At most one @PGresult@ is resident at any time.
withStmtStreaming
    :: (MonadIO m)
    => PgConn
    -> ByteString
    -> [PersistValue]
    -> Acquire (ConduitM () [PersistValue] m ())
withStmtStreaming pc sql vals =
    pull `fmap` mkAcquire openS closeS
  where
    openS = do
        drainPending pc
        let (rewrittenSQL, remainingVals) = inlineAndRewrite sql vals
            params = map encodePersistValue remainingVals
        ok <- pgSendQueryParams pc rewrittenSQL params LibPQ.Binary
        unless ok $ do
            merr <- LibPQ.errorMessage (pgConn pc)
            throwIO $ PipelineExecError (fromMaybe "sendQueryParams failed" merr)
        -- Activate row-fetch mode immediately after sendQueryParams
        activateFetchMode pc
        _ <- pgSendFlushRequest pc
        pgFlush pc
        -- Return an IORef that tracks whether we have fully consumed
        -- the result stream.  closeS uses this for cleanup.
        doneRef <- newIORef False
        return doneRef

    closeS doneRef = do
        done <- readIORef doneRef
        unless done $ drainStreamRemainder pc

    -- The conduit body: all libpq result I/O happens here, interleaved
    -- with yield.  This is what makes it a true streaming source.
    pull doneRef = do
        mfirst <- liftIO $ pgGetResult pc
        case mfirst of
            Nothing -> do
                -- NULL right away = empty result (protocol: no rows)
                liftIO $ writeIORef doneRef True
            Just first -> do
                st <- liftIO $ rawResultStatusInt first
                -- Extract column metadata from the first result.
                -- All subsequent results share the same column layout.
                oids <- liftIO $ getColumnOids first
                -- Process the first result and enter the streaming loop
                case () of
                    _ | st == PGRES_SINGLE_TUPLE || st == PGRES_TUPLES_CHUNK -> do
                            yieldRowsAndFree first oids
                            streamLoop oids doneRef
                      | st == PGRES_TUPLES_OK -> do
                            -- Zero-row result: the query returned no data.
                            liftIO $ LibPQ.unsafeFreeResult first
                            -- Consume the NULL separator
                            _ <- liftIO $ pgGetResult pc
                            liftIO $ writeIORef doneRef True
                      | st == PGRES_FATAL_ERROR -> do
                            merr <- liftIO $ LibPQ.resultErrorMessage first
                            liftIO $ LibPQ.unsafeFreeResult first
                            -- Consume NULL separator
                            _ <- liftIO $ pgGetResult pc
                            liftIO $ syncPipeline pc
                            liftIO $ writeIORef doneRef True
                            liftIO $ throwIO $ PipelineExecError
                                (fromMaybe "query error in pipeline (streaming)" merr)
                      | otherwise -> do
                            liftIO $ LibPQ.unsafeFreeResult first
                            _ <- liftIO $ pgGetResult pc
                            liftIO $ writeIORef doneRef True
                            liftIO $ throwIO $ PipelineExecError $
                                "unexpected result status in streaming mode: "
                                    <> B8.pack (show st)

    -- Core streaming loop: fetch next PGresult, yield its rows, free it.
    -- Each PGresult is freed BEFORE fetching the next one.
    streamLoop oids doneRef = do
        mret <- liftIO $ pgGetResult pc
        case mret of
            Nothing -> do
                -- NULL separator: the query's result stream is fully consumed.
                liftIO $ writeIORef doneRef True
            Just ret -> do
                st <- liftIO $ rawResultStatusInt ret
                case () of
                    _ | st == PGRES_SINGLE_TUPLE || st == PGRES_TUPLES_CHUNK -> do
                            yieldRowsAndFree ret oids
                            streamLoop oids doneRef
                      | st == PGRES_TUPLES_OK -> do
                            -- End marker (0 rows).  Free and consume NULL separator.
                            liftIO $ LibPQ.unsafeFreeResult ret
                            _ <- liftIO $ pgGetResult pc
                            liftIO $ writeIORef doneRef True
                      | st == PGRES_FATAL_ERROR -> do
                            merr <- liftIO $ LibPQ.resultErrorMessage ret
                            liftIO $ LibPQ.unsafeFreeResult ret
                            _ <- liftIO $ pgGetResult pc
                            liftIO $ syncPipeline pc
                            liftIO $ writeIORef doneRef True
                            liftIO $ throwIO $ PipelineExecError
                                (fromMaybe "query error in pipeline (streaming)" merr)
                      | otherwise -> do
                            liftIO $ LibPQ.unsafeFreeResult ret
                            _ <- liftIO $ pgGetResult pc
                            liftIO $ writeIORef doneRef True
                            liftIO $ throwIO $ PipelineExecError $
                                "unexpected result status in streaming mode: "
                                    <> B8.pack (show st)

-- | Extract column (index, OID) pairs from a result.
getColumnOids :: LibPQ.Result -> IO [(LibPQ.Column, LibPQ.Oid)]
getColumnOids ret = do
    cols <- LibPQ.nfields ret
    ireplicateM cols $ \col -> do
        oid <- LibPQ.ftype ret col
        return (col, oid)

-- | Yield all rows from a @PGresult@ via the conduit, then free the result.
yieldRowsAndFree
    :: (MonadIO m)
    => LibPQ.Result
    -> [(LibPQ.Column, LibPQ.Oid)]
    -> ConduitM () [PersistValue] m ()
yieldRowsAndFree ret oids = do
    rowCount <- liftIO $ LibPQ.ntuples ret
    go (LibPQ.Row 0) rowCount
    liftIO $ LibPQ.unsafeFreeResult ret
  where
    go !row rowCount
        | row == rowCount = return ()
        | otherwise = do
            vals' <- liftIO $ forM oids $ \(col, oid) -> do
                mbs <- LibPQ.getvalue' ret row col
                case decodePersistValue oid mbs of
                    Left err -> fail $ "decodePersistValue: " ++ T.unpack err
                    Right val -> return val
            yield vals'
            go (row + 1) rowCount

-- | Extract column metadata as a 'V.Vector' of @(Column, PgType)@ pairs
-- for use with 'PgRowEnv'.
getColumnPgTypes :: LibPQ.Result -> IO (V.Vector (LibPQ.Column, PgType))
getColumnPgTypes ret = do
    cols <- LibPQ.nfields ret
    V.fromList <$> ireplicateM cols (\col -> do
        oid <- LibPQ.ftype ret col
        return (col, fromOid oid))

-- | Yield all rows from a @PGresult@ decoded directly via 'FromRow',
-- then free the result.  No 'PersistValue' intermediary.
--
-- Uses 'prepareRow' to resolve all 'FieldRunner's once from column
-- metadata, then applies the prepared 'RowDecoder' to each row.
yieldRowsDirectAndFree
    :: (FromRow PgRowEnv a, MonadIO m)
    => LibPQ.Result
    -> V.Vector (LibPQ.Column, PgType)
    -> OidCache
    -> ConduitM () a m ()
yieldRowsDirectAndFree ret colTypes cache = do
    rowCount <- liftIO $ LibPQ.ntuples ret
    case rowCount of
        LibPQ.Row 0 -> return ()
        _ -> do
            let metaEnv = PgRowEnv ret (LibPQ.Row 0) colTypes cache
            ctr <- liftIO newCounter
            decoder <- liftIO $ prepareRow metaEnv ctr
                (\e -> throwIO $ PipelineExecError $ T.encodeUtf8 e)
                pure
            go decoder (LibPQ.Row 0) rowCount
    liftIO $ LibPQ.unsafeFreeResult ret
  where
    go !decoder !row !rowCount
        | row == rowCount = return ()
        | otherwise = do
            let env = PgRowEnv ret row colTypes cache
            val <- liftIO $ runRowDecoderCPS decoder env
                (throwIO . PipelineExecError . T.encodeUtf8)
                pure
            yield val
            go decoder (row + 1) rowCount

-- | Send a query, handling both @?@ and @$N@ parameter styles.
--
-- If the SQL contains @$N@ placeholders (detected by 'detectParamStyle'),
-- it is passed through to libpq as-is with the parameter array indexed by
-- @$N@ number.  Otherwise, @?@ placeholders are rewritten to @$1, $2, ..@
-- via 'inlineAndRewrite'.
sendQueryWithParams
    :: PgConn
    -> ByteString
    -> [PersistValue]
    -> IO Bool
sendQueryWithParams pc sql vals = case detectParamStyle sql of
    QuestionMarkParams ->
        let (rewritten, remaining) = inlineAndRewrite sql vals
            params = map encodePersistValue remaining
        in pgSendQueryParams pc rewritten params LibPQ.Binary
    NumberedParams _maxN ->
        let params = map encodePersistValue vals
        in pgSendQueryParams pc sql params LibPQ.Binary

---------------------------------------------------------------------------
-- HasDirectQuery instance
---------------------------------------------------------------------------

instance HasDirectQuery (WriteBackend PostgreSQLBackend) where
    type Env (WriteBackend PostgreSQLBackend) = PgRowEnv
    type Param (WriteBackend PostgreSQLBackend) = PgParam
    directQuerySource backend sql params =
        case getPipelineConn backend of
            Nothing -> error "persistent-postgresql-ng: no PgConn in vault"
            Just pc ->
                let sqlBS = T.encodeUtf8 sql
                in pull `fmap` mkAcquire (openDQ pc sqlBS) closeDQ
      where
        paramList = V.toList params

        openDQ pc sqlBS = do
            drainPending pc
            cache <- readIORef (pgOidCache pc)
            ok <- sendDirectParams pc sqlBS paramList
            unless ok $ do
                merr <- LibPQ.errorMessage (pgConn pc)
                throwIO $ PipelineExecError (fromMaybe "sendQueryParams failed" merr)
            _ <- pgSendFlushRequest pc
            pgFlush pc
            ret <- readOneQueryResult pc
            colTypes <- getColumnPgTypes ret
            rowCount <- LibPQ.ntuples ret
            return (ret, rowCount, colTypes, cache)

        closeDQ (ret, _, _, _) = LibPQ.unsafeFreeResult ret

        pull (ret, rowCount, colTypes, cache) = go (LibPQ.Row 0)
          where
            go !row
                | row == rowCount = return ()
                | otherwise = do
                    yield (PgRowEnv ret row colTypes cache)
                    go (row + 1)

instance HasDirectQuery (ReadBackend PostgreSQLBackend) where
    type Env (ReadBackend PostgreSQLBackend) = PgRowEnv
    type Param (ReadBackend PostgreSQLBackend) = PgParam
    directQuerySource backend sql params =
        directQuerySource (writeFromRead backend) sql params
      where
        writeFromRead :: ReadBackend PostgreSQLBackend -> WriteBackend PostgreSQLBackend
        writeFromRead (ReadBackend pg) = WriteBackend pg

-- | Send a query with pre-encoded parameters (the direct-encode path).
--
-- Handles both @?@ and @$N@ placeholder styles: if @?@ placeholders are
-- detected, they are rewritten to @$1, $2, ...@ via 'rewritePlaceholders'.
-- Unlike 'sendQueryWithParams', no IN-clause collapsing or unescaped
-- literal inlining is performed -- the direct path assumes the caller
-- provides final SQL and properly typed parameters.
sendDirectParams
    :: PgConn
    -> ByteString
    -> [PgParam]
    -> IO Bool
sendDirectParams pc sql params = case detectParamStyle sql of
    QuestionMarkParams ->
        let (rewritten, _count) = rewritePlaceholders sql
        in pgSendQueryParams pc rewritten (map pgParamToLibPQ params) LibPQ.Binary
    NumberedParams _maxN ->
        pgSendQueryParams pc sql (map pgParamToLibPQ params) LibPQ.Binary

-- | Activate the appropriate row-fetch mode for the query just sent.
-- Must be called immediately after 'pgSendQueryParams', before any
-- other operation on the connection.
activateFetchMode :: PgConn -> IO ()
activateFetchMode pc =
    case pgFetchMode pc of
        FetchAll -> return ()
        FetchSingleRow -> do
            ok <- LibPQ.setSingleRowMode (pgConn pc)
            unless ok $
                throwIO $ PipelineExecError "failed to set single-row mode"
        FetchChunked n -> do
            ok <- setChunkedRowsMode (pgConn pc) n
            unless ok $
                throwIO $ PipelineExecError "failed to set chunked rows mode"

-- | Drain any remaining results from a streaming query.  Used by closeS
-- when the conduit consumer stops pulling before the result stream is
-- exhausted (e.g. @take 5@ on a large query).
drainStreamRemainder :: PgConn -> IO ()
drainStreamRemainder pc = go
  where
    go = do
        mret <- pgGetResult pc
        case mret of
            Nothing -> return ()  -- NULL separator reached, done
            Just ret -> do
                st <- rawResultStatusInt ret
                LibPQ.unsafeFreeResult ret
                case () of
                    _ | st == PGRES_SINGLE_TUPLE || st == PGRES_TUPLES_CHUNK ->
                            go  -- more data, keep draining
                      | st == PGRES_TUPLES_OK -> do
                            -- End marker.  Consume the NULL separator.
                            _ <- pgGetResult pc
                            return ()
                      | otherwise ->
                            -- Error or unexpected status; consume NULL separator
                            -- and stop.  Pipeline sync will be handled elsewhere.
                            do _ <- pgGetResult pc
                               return ()

-- Index-based monadic iteration, avoiding intermediate list allocation.

ireplicateM :: (Monad m, Eq i, Num i) => i -> (i -> m a) -> m [a]
ireplicateM n f = go 0
  where
    go i
        | i == n    = pure []
        | otherwise = f i >>= \a -> (a :) <$> go (i + 1)
{-# INLINABLE ireplicateM #-}

-- SQL generation functions, adapted from existing persistent-postgresql

insertSql' :: EntityDef -> [PersistValue] -> InsertSqlResult
insertSql' ent vals =
    case getEntityId ent of
        EntityIdNaturalKey _pdef ->
            ISRManyKeys sql vals
        EntityIdField field ->
            ISRSingle (sql <> " RETURNING " <> escapeF (fieldDB field))
  where
    (fieldNames, placeholders) = unzip (Util.mkInsertPlaceholders ent escapeF)
    sql =
        T.concat
            [ "INSERT INTO "
            , escapeE $ getEntityDBName ent
            , if null (getEntityFields ent)
                then " DEFAULT VALUES"
                else
                    T.concat
                        [ "("
                        , T.intercalate "," fieldNames
                        , ") VALUES("
                        , T.intercalate "," placeholders
                        , ")"
                        ]
            ]

upsertSql' :: EntityDef -> NonEmpty (FieldNameHS, FieldNameDB) -> Text -> Text
upsertSql' ent uniqs updateVal =
    T.concat
        [ "INSERT INTO "
        , escapeE (getEntityDBName ent)
        , "("
        , T.intercalate "," fieldNames
        , ") VALUES ("
        , T.intercalate "," placeholders
        , ") ON CONFLICT ("
        , T.intercalate "," $ map (escapeF . snd) (NEL.toList uniqs)
        , ") DO UPDATE SET "
        , updateVal
        , " WHERE "
        , wher
        , " RETURNING ??"
        ]
  where
    (fieldNames, placeholders) = unzip (Util.mkInsertPlaceholders ent escapeF)
    wher = T.intercalate " AND " $ map (singleClause . snd) $ NEL.toList uniqs
    singleClause :: FieldNameDB -> Text
    singleClause field = escapeE (getEntityDBName ent) <> "." <> (escapeF field) <> " =?"

insertManySql' :: EntityDef -> [[PersistValue]] -> InsertSqlResult
insertManySql' ent valss =
    ISRSingleCustom sql params
  where
    fields = filter isFieldNotGenerated (getEntityFields ent)
    fieldNames = map (escapeF . fieldDB) fields
    typeCasts = map (unnestTypeCast . fieldSqlType) fields
    unnestArgs = map ("?" <>) typeCasts
    sql =
        T.concat
            [ "INSERT INTO "
            , escapeE (getEntityDBName ent)
            , "("
            , T.intercalate "," fieldNames
            , ") SELECT * FROM UNNEST("
            , T.intercalate "," unnestArgs
            , ") RETURNING "
            , Util.commaSeparated $ NEL.toList $ Util.dbIdColumnsEsc escapeF ent
            ]
    params = map PersistArray (transpose valss)

-- | Hook for 'connInsertMany_Custom': UNNEST-based bulk insert (no RETURNING).
insertMany_Hook :: EntityDef -> [[PersistValue]] -> (Text, [PersistValue])
insertMany_Hook ent valss = (unnestInsertSql ent False, map PersistArray (transpose valss))

-- | Hook for 'connPutManyCustom': UNNEST-based bulk upsert.
putManyHook :: EntityDef -> [[PersistValue]] -> (Text, [PersistValue])
putManyHook ent valss =
    (sql, map PersistArray (transpose valss))
  where
    fields = filter isFieldNotGenerated (getEntityFields ent)
    fieldDbToText = escapeF . fieldDB
    table = escapeE (getEntityDBName ent)
    columns = map fieldDbToText fields
    typeCasts = map (unnestTypeCast . fieldSqlType) fields
    unnestArgs = map ("?" <>) typeCasts
    conflictColumns =
        concatMap
            (map (escapeF . snd) . NEL.toList . uniqueFields)
            (getEntityUniques ent)
    updates = map (\c -> c <> "=EXCLUDED." <> c) columns
    sql = T.concat
        [ "INSERT INTO ", table
        , "(", T.intercalate "," columns, ")"
        , " SELECT * FROM UNNEST("
        , T.intercalate "," unnestArgs
        , ")"
        , " ON CONFLICT ("
        , T.intercalate "," conflictColumns
        , ") DO UPDATE SET "
        , T.intercalate "," updates
        ]

-- | Hook for 'connRepsertManyCustom': UNNEST-based bulk repsert (conflict on PK).
repsertManyHook :: EntityDef -> [[PersistValue]] -> (Text, [PersistValue])
repsertManyHook ent valss =
    (sql, map PersistArray (transpose valss))
  where
    allFields = NEL.toList $ keyAndEntityFields ent
    fields = filter isFieldNotGenerated allFields
    fieldDbToText = escapeF . fieldDB
    table = escapeE (getEntityDBName ent)
    columns = map fieldDbToText fields
    typeCasts = map (unnestTypeCast . fieldSqlType) fields
    unnestArgs = map ("?" <>) typeCasts
    conflictColumns =
        NEL.toList $ escapeF . fieldDB <$> getEntityKeyFields ent
    keyFieldNames = map (escapeF . fieldDB) (NEL.toList $ getEntityKeyFields ent)
    updates =
        map (\c -> c <> "=EXCLUDED." <> c) $
            filter (`notElem` keyFieldNames) columns
    sql = T.concat
        [ "INSERT INTO ", table
        , "(", T.intercalate "," columns, ")"
        , " SELECT * FROM UNNEST("
        , T.intercalate "," unnestArgs
        , ")"
        , " ON CONFLICT ("
        , T.intercalate "," conflictColumns
        , ") DO UPDATE SET "
        , case updates of
            [] -> case columns of
                (c:_) -> c <> "=" <> table <> "." <> c
                _ -> error "repsertManyHook: entity has no columns"
            _ -> T.intercalate "," updates
        ]

migrate'
    :: BackendSpecificOverrides
    -> [EntityDef]
    -> (Text -> IO Statement)
    -> EntityDef
    -> IO (Either [Text] CautiousMigration)
migrate' overrides allDefs getter entity =
    fmap (fmap $ map showAlterDb) $
        migrateStructured overrides allDefs getter entity

-- | Version comparison for upsert support (>= 9.5)
upsertFunction :: a -> NonEmpty Word -> Maybe a
upsertFunction f version =
    if version >= postgres9dot5
        then Just f
        else Nothing
  where
    postgres9dot5 :: NonEmpty Word
    postgres9dot5 = 9 NEL.:| [5]

-- putManySql / repsertManySql

putManySql :: EntityDef -> Int -> Text
putManySql ent n = putManySql' conflictColumns fields ent n
  where
    fields = getEntityFields ent
    conflictColumns =
        concatMap
            (map (escapeF . snd) . NEL.toList . uniqueFields)
            (getEntityUniques ent)

repsertManySql :: EntityDef -> Int -> Text
repsertManySql ent n = putManySql' conflictColumns fields ent n
  where
    fields = NEL.toList $ keyAndEntityFields ent
    conflictColumns = NEL.toList $ escapeF . fieldDB <$> getEntityKeyFields ent

putManySql' :: [Text] -> [FieldDef] -> EntityDef -> Int -> Text
putManySql' conflictColumns (filter isFieldNotGenerated -> fields) ent n = q
  where
    fieldDbToText = escapeF . fieldDB
    mkAssignment f = T.concat [f, "=EXCLUDED.", f]

    table = escapeE . getEntityDBName $ ent
    columns = Util.commaSeparated $ map fieldDbToText fields
    placeholders = map (const "?") fields
    updates = map (mkAssignment . fieldDbToText) fields

    q =
        T.concat
            [ "INSERT INTO "
            , table
            , Util.parenWrapped columns
            , " VALUES "
            , Util.commaSeparated
                . replicate n
                . Util.parenWrapped
                . Util.commaSeparated
                $ placeholders
            , " ON CONFLICT "
            , Util.parenWrapped . Util.commaSeparated $ conflictColumns
            , " DO UPDATE SET "
            , Util.commaSeparated updates
            ]

-------------------------------------------------------------------------------
-- Optimized batch operations
--
-- These standalone functions generate more efficient SQL than the default
-- persistent typeclass methods. They use PostgreSQL-specific features
-- (= ANY for key lookups, UNNEST for columnar inserts) to minimize bind
-- parameters and improve query plan caching.
-------------------------------------------------------------------------------

-- | Retrieve multiple records by key using a single array parameter.
--
-- Generates @SELECT ... WHERE id = ANY($1)@ instead of the default
-- @WHERE id=? OR id=? OR ...@, reducing bind parameters from N to 1
-- and improving query plan caching (the query shape is constant
-- regardless of how many keys are requested).
--
-- Only supports single-column keys (the common auto-increment case).
-- For composite keys, falls back to the default 'getMany'.
getManyKeys
    :: forall record m
     . ( PersistEntity record
       , PersistEntityBackend record ~ SqlBackend
       , MonadIO m
       )
    => [Key record]
    -> ReaderT SqlBackend m (Map.Map (Key record) record)
getManyKeys [] = return Map.empty
getManyKeys ks = do
    let t = entityDef (Nothing :: Maybe record)
        idCols = NEL.toList $ Util.dbIdColumnsEsc escapeF t
    case idCols of
        [idCol] -> do
            let sql = T.concat
                    [ "SELECT ?? FROM "
                    , escapeE (getEntityDBName t)
                    , " WHERE "
                    , idCol
                    , " = ANY(?)"
                    ]
                keyVals = map (headErr . keyToValues) ks
            entities <- rawSql sql [PersistArray keyVals]
            return $ Map.fromList $
                map (\(e :: Entity record) -> (entityKey e, entityVal e)) entities
        _ ->
            -- Composite key: fall back to persistent's default OR-based approach
            getMany ks
  where
    headErr [] = error "getManyKeys: keyToValues returned empty list"
    headErr (x:_) = x

-- | Delete multiple records by key using a single array parameter.
--
-- Generates @DELETE FROM ... WHERE id = ANY($1)@ instead of issuing
-- N individual @DELETE@ statements. In pipeline mode this is
-- fire-and-forget, so N deletes that would normally be N pipelined
-- commands become a single command.
--
-- Only supports single-column keys. For composite keys, falls back
-- to individual deletes.
deleteManyKeys
    :: forall record m
     . ( PersistEntity record
       , PersistEntityBackend record ~ SqlBackend
       , MonadIO m
       )
    => [Key record]
    -> ReaderT SqlBackend m ()
deleteManyKeys [] = return ()
deleteManyKeys ks = do
    let t = entityDef (Nothing :: Maybe record)
        idCols = NEL.toList $ Util.dbIdColumnsEsc escapeF t
    case idCols of
        [idCol] -> do
            let sql = T.concat
                    [ "DELETE FROM "
                    , escapeE (getEntityDBName t)
                    , " WHERE "
                    , idCol
                    , " = ANY(?)"
                    ]
                keyVals = map (headErr . keyToValues) ks
            rawExecute sql [PersistArray keyVals]
        _ ->
            mapM_ delete ks
  where
    headErr [] = error "deleteManyKeys: keyToValues returned empty list"
    headErr (x:_) = x

-- | Insert multiple records using PostgreSQL @UNNEST@ for columnar
-- parameter binding. Returns the generated keys.
--
-- Generates:
--
-- @
-- INSERT INTO t (col1, col2, ...)
-- SELECT * FROM UNNEST(?::type1[], ?::type2[], ...)
-- RETURNING id
-- @
--
-- This uses M array parameters (one per column) instead of N*M scalar
-- parameters (one per field per row), avoiding PostgreSQL's per-query
-- parameter limit and improving throughput for large batches.
insertManyUnnest
    :: forall record m
     . ( PersistEntity record
       , PersistEntityBackend record ~ SqlBackend
       , MonadIO m
       , SafeToInsert record
       )
    => [record]
    -> ReaderT SqlBackend m [Key record]
insertManyUnnest [] = return []
insertManyUnnest records = do
    let t = entityDef (Nothing :: Maybe record)
        sql = unnestInsertSql t True
        params = unnestInsertParams records
    rawSql sql params

-- | Like 'insertManyUnnest' but does not return keys.
--
-- In pipeline mode this is fire-and-forget: the @INSERT@ is sent without
-- waiting for a response, and errors surface at the next drain point.
insertManyUnnest_
    :: forall record m
     . ( PersistEntity record
       , PersistEntityBackend record ~ SqlBackend
       , MonadIO m
       , SafeToInsert record
       )
    => [record]
    -> ReaderT SqlBackend m ()
insertManyUnnest_ [] = return ()
insertManyUnnest_ records = do
    let t = entityDef (Nothing :: Maybe record)
        sql = unnestInsertSql t False
        params = unnestInsertParams records
    rawExecute sql params

-- | Upsert multiple records using @UNNEST@ + @ON CONFLICT DO UPDATE SET@.
--
-- Generates:
--
-- @
-- INSERT INTO t (cols)
-- SELECT * FROM UNNEST(?::type1[], ?::type2[], ...)
-- ON CONFLICT (unique_cols) DO UPDATE SET col1=EXCLUDED.col1, ...
-- @
--
-- Uses M array parameters (one per column) for the entire batch.
-- Falls back to 'insertManyUnnest_' if the entity has no unique
-- constraints.
putManyUnnest
    :: forall record m
     . ( PersistEntity record
       , PersistEntityBackend record ~ SqlBackend
       , MonadIO m
       , SafeToInsert record
       )
    => [record]
    -> ReaderT SqlBackend m ()
putManyUnnest [] = return ()
putManyUnnest records = do
    let t = entityDef (Nothing :: Maybe record)
        uniqs = getEntityUniques t
    case uniqs of
        [] -> insertManyUnnest_ records
        _ -> do
            let fields = filter isFieldNotGenerated (getEntityFields t)
                fieldDbToText = escapeF . fieldDB
                table = escapeE (getEntityDBName t)
                columns = map fieldDbToText fields
                typeCasts = map (unnestTypeCast . fieldSqlType) fields
                unnestArgs = map ("?" <>) typeCasts
                conflictColumns =
                    concatMap
                        (map (escapeF . snd) . NEL.toList . uniqueFields)
                        uniqs
                updates = map (\c -> c <> "=EXCLUDED." <> c) columns
                sql = T.concat
                    [ "INSERT INTO ", table
                    , "(", T.intercalate "," columns, ")"
                    , " SELECT * FROM UNNEST("
                    , T.intercalate "," unnestArgs
                    , ")"
                    , " ON CONFLICT ("
                    , T.intercalate "," conflictColumns
                    , ") DO UPDATE SET "
                    , T.intercalate "," updates
                    ]
                params = unnestInsertParams records
            rawExecute sql params

-- | Repsert (replace-or-insert) multiple records using @UNNEST@ +
-- @ON CONFLICT (primary key) DO UPDATE SET@.
--
-- Unlike 'putManyUnnest' which conflicts on unique constraints, this
-- conflicts on the primary key columns and includes them in the
-- @INSERT@.
--
-- Uses M array parameters (one per column) for the entire batch.
repsertManyUnnest
    :: forall record m
     . ( PersistEntity record
       , PersistEntityBackend record ~ SqlBackend
       , MonadIO m
       )
    => [(Key record, record)]
    -> ReaderT SqlBackend m ()
repsertManyUnnest [] = return ()
repsertManyUnnest krs = do
    let t = entityDef (Nothing :: Maybe record)
        allFields = NEL.toList $ keyAndEntityFields t
        fields = filter isFieldNotGenerated allFields
        fieldDbToText = escapeF . fieldDB
        table = escapeE (getEntityDBName t)
        columns = map fieldDbToText fields
        typeCasts = map (unnestTypeCast . fieldSqlType) fields
        unnestArgs = map (\tc -> "?" <> tc) typeCasts
        conflictColumns =
            NEL.toList $ escapeF . fieldDB <$> getEntityKeyFields t
        -- Update all non-key fields on conflict
        keyFieldNames = map fieldDB (NEL.toList $ getEntityKeyFields t)
        updates =
            map (\c -> c <> "=EXCLUDED." <> c) $
                filter (\c -> escapeF `fmap` (lookup' c keyFieldNames) == Nothing) columns
        sql = T.concat
            [ "INSERT INTO ", table
            , "(", T.intercalate "," columns, ")"
            , " SELECT * FROM UNNEST("
            , T.intercalate "," unnestArgs
            , ") ON CONFLICT ("
            , T.intercalate "," conflictColumns
            , ") DO UPDATE SET "
            , case updates of
                [] -> case columns of
                    (c:_) -> c <> "=" <> table <> "." <> c
                    [] -> error "repsertManyUnnest: entity has no columns"
                _ -> T.intercalate "," updates
            ]
        -- Build values: for each (key, record) pair, produce key columns ++ entity columns
        -- matching keyAndEntityFields order (minus generated columns).
        rowValues = map (repsertRowValues t) krs
        params = map PersistArray (transpose rowValues)
    rawExecute sql params
  where
    -- Check if any FieldNameDB matches (by comparing the raw DB name)
    lookup' :: Text -> [FieldNameDB] -> Maybe FieldNameDB
    lookup' _ [] = Nothing
    lookup' col (fn:fns)
        | escapeF fn == col = Just fn
        | otherwise = lookup' col fns

    repsertRowValues :: EntityDef -> (Key record, record) -> [PersistValue]
    repsertRowValues ent (k, r) =
        case entityPrimary ent of
            Nothing -> keyToValues k <> Util.mkInsertValues r
            Just _ -> Util.mkInsertValues r

-- | Generate @INSERT ... SELECT * FROM UNNEST(...)@ SQL, optionally
-- with a @RETURNING@ clause.
unnestInsertSql :: EntityDef -> Bool -> Text
unnestInsertSql t withReturning =
    T.concat
        [ "INSERT INTO "
        , escapeE (getEntityDBName t)
        , "("
        , T.intercalate "," fieldNames
        , ") SELECT * FROM UNNEST("
        , T.intercalate "," unnestArgs
        , ")"
        , if withReturning
            then " RETURNING "
                <> (T.intercalate "," . NEL.toList $
                        Util.dbIdColumnsEsc escapeF t)
            else ""
        ]
  where
    fields = filter isFieldNotGenerated (getEntityFields t)
    fieldNames = map (escapeF . fieldDB) fields
    typeCasts = map (unnestTypeCast . fieldSqlType) fields
    unnestArgs = map (\tc -> "?" <> tc) typeCasts

-- | Transpose record values from row-major to column-major and wrap
-- each column in a 'PersistArray'.
unnestInsertParams :: (PersistEntity record) => [record] -> [PersistValue]
unnestInsertParams records =
    let rowValues = map Util.mkInsertValues records
    in map PersistArray (transpose rowValues)

-- | Map a 'SqlType' to a PostgreSQL array type cast for @UNNEST@
-- parameters, e.g. @SqlInt64@ becomes @\"::int8[]\"@.
unnestTypeCast :: SqlType -> Text
unnestTypeCast SqlString = "::varchar[]"
unnestTypeCast SqlInt32 = "::int4[]"
unnestTypeCast SqlInt64 = "::int8[]"
unnestTypeCast SqlReal = "::float8[]"
unnestTypeCast (SqlNumeric _ _) = "::numeric[]"
unnestTypeCast SqlBool = "::boolean[]"
unnestTypeCast SqlDay = "::date[]"
unnestTypeCast SqlTime = "::time[]"
unnestTypeCast SqlDayTime = "::timestamptz[]"
unnestTypeCast SqlBlob = "::bytea[]"
unnestTypeCast (SqlOther t) = "::" <> t <> "[]"

-- | Get the SQL string for the table that a PersistEntity represents.
tableName :: (PersistEntity record) => record -> Text
tableName = escapeE . tableDBName

-- | Get the SQL string for the field that an EntityField represents.
fieldName :: (PersistEntity record) => EntityField record typ -> Text
fieldName = escapeF . fieldDBName

-- HandleUpdateCollision and upsert functions

-- | This type is used to determine how to update rows using Postgres'
-- @INSERT ... ON CONFLICT KEY UPDATE@ functionality.
data HandleUpdateCollision record where
    CopyField :: EntityField record typ -> HandleUpdateCollision record
    CopyUnlessEq
        :: (PersistField typ)
        => EntityField record typ
        -> typ
        -> HandleUpdateCollision record

-- | Copy the field into the database only if the value in the
-- corresponding record is non-@NULL@.
copyUnlessNull
    :: (PersistField typ)
    => EntityField record (Maybe typ)
    -> HandleUpdateCollision record
copyUnlessNull field = CopyUnlessEq field Nothing

-- | Copy the field into the database only if the value in the
-- corresponding record is non-empty.
copyUnlessEmpty
    :: (Monoid.Monoid typ, PersistField typ)
    => EntityField record typ
    -> HandleUpdateCollision record
copyUnlessEmpty field = CopyUnlessEq field Monoid.mempty

-- | Copy the field into the database only if the field is not equal to the
-- provided value.
copyUnlessEq
    :: (PersistField typ)
    => EntityField record typ
    -> typ
    -> HandleUpdateCollision record
copyUnlessEq = CopyUnlessEq

-- | Copy the field directly from the record.
copyField
    :: (PersistField typ) => EntityField record typ -> HandleUpdateCollision record
copyField = CopyField

upsertWhere
    :: ( backend ~ PersistEntityBackend record
       , PersistEntity record
       , PersistEntityBackend record ~ SqlBackend
       , MonadIO m
       , PersistStore backend
       , BackendCompatible SqlBackend backend
       , OnlyOneUniqueKey record
       )
    => record
    -> [Update record]
    -> [Filter record]
    -> ReaderT backend m ()
upsertWhere record updates filts =
    upsertManyWhere [record] [] updates filts

upsertManyWhere
    :: forall record backend m
     . ( backend ~ PersistEntityBackend record
       , BackendCompatible SqlBackend backend
       , PersistEntityBackend record ~ SqlBackend
       , PersistEntity record
       , OnlyOneUniqueKey record
       , MonadIO m
       )
    => [record]
    -> [HandleUpdateCollision record]
    -> [Update record]
    -> [Filter record]
    -> ReaderT backend m ()
upsertManyWhere [] _ _ _ = return ()
upsertManyWhere records fieldValues updates filters = do
    conn <- asks projectBackend
    let
        uniqDef = onlyOneUniqueDef (Proxy :: Proxy record)
    uncurry rawExecute $
        mkBulkUpsertQuery records conn fieldValues updates filters uniqDef

excludeNotEqualToOriginal
    :: (PersistField typ, PersistEntity rec)
    => EntityField rec typ
    -> Filter rec
excludeNotEqualToOriginal field =
    Filter
        { filterField = field
        , filterFilter = Ne
        , filterValue =
            UnsafeValue $
                PersistLiteral_
                    Unescaped
                    bsForExcludedField
        }
  where
    bsForExcludedField =
        T.encodeUtf8 $
            "EXCLUDED." <> fieldName field

mkBulkUpsertQuery
    :: ( PersistEntity record
       , PersistEntityBackend record ~ SqlBackend
       , OnlyOneUniqueKey record
       )
    => [record]
    -> SqlBackend
    -> [HandleUpdateCollision record]
    -> [Update record]
    -> [Filter record]
    -> UniqueDef
    -> (Text, [PersistValue])
mkBulkUpsertQuery records conn fieldValues updates filters uniqDef =
    (q, recordValues <> updsValues <> copyUnlessValues <> whereVals)
  where
    mfieldDef x = case x of
        CopyField rec -> Right (fieldDbToText (persistFieldDef rec))
        CopyUnlessEq rec val -> Left (fieldDbToText (persistFieldDef rec), toPersistValue val)
    (fieldsToMaybeCopy, updateFieldNames) = partitionEithers $ map mfieldDef fieldValues
    fieldDbToText = escapeF . fieldDB
    entityDef' = entityDef records
    conflictColumns =
        map (escapeF . snd) $ NEL.toList $ uniqueFields uniqDef
    firstField = case entityFieldNames of
        [] -> error "The entity you're trying to insert does not have any fields."
        (field : _) -> field
    entityFieldNames = map fieldDbToText (getEntityFields entityDef')
    nameOfTable = escapeE . getEntityDBName $ entityDef'
    copyUnlessValues = map snd fieldsToMaybeCopy
    recordValues = concatMap (map toPersistValue . toPersistFields) records
    recordPlaceholders =
        Util.commaSeparated
            $ map
                (Util.parenWrapped . Util.commaSeparated . map (const "?") . toPersistFields)
            $ records
    mkCondFieldSet n _ =
        T.concat
            [ n
            , "=COALESCE("
            , "NULLIF("
            , "EXCLUDED."
            , n
            , ","
            , "?"
            , ")"
            , ","
            , nameOfTable
            , "."
            , n
            , ")"
            ]
    condFieldSets = map (uncurry mkCondFieldSet) fieldsToMaybeCopy
    fieldSets = map (\n -> T.concat [n, "=EXCLUDED.", n]) updateFieldNames
    upds =
        map
            (Util.mkUpdateText' escapeF (\n -> T.concat [nameOfTable, ".", n]))
            updates
    updsValues = map (\(Update _ val _) -> toPersistValue val) updates
    (wher, whereVals) =
        if null filters
            then ("", [])
            else (filterClauseWithVals (Just PrefixTableName) conn filters)
    updateText =
        case fieldSets <> upds <> condFieldSets of
            [] ->
                T.concat [firstField, "=", nameOfTable, ".", firstField]
            xs ->
                Util.commaSeparated xs
    q =
        T.concat
            [ "INSERT INTO "
            , nameOfTable
            , Util.parenWrapped . Util.commaSeparated $ entityFieldNames
            , " VALUES "
            , recordPlaceholders
            , " ON CONFLICT "
            , Util.parenWrapped $ Util.commaSeparated $ conflictColumns
            , " DO UPDATE SET "
            , updateText
            , wher
            ]

-- | Enable a Postgres extension.
migrateEnableExtension :: Text -> Migration
migrateEnableExtension extName = WriterT $ WriterT $ do
    res :: [Single Int] <-
        rawSql
            "SELECT COUNT(*) FROM pg_catalog.pg_extension WHERE extname = ?"
            [PersistText extName]
    if res == [Single 0]
        then return (((), []), [(False, "CREATe EXTENSION \"" <> extName <> "\"")])
        else return (((), []), [])

-- | Mock a migration even when the database is not present.
mockMigration :: Migration -> IO ()
mockMigration mig = do
    smap <- newIORef mempty
    let
        mockMigrateOverrides = emptyBackendSpecificOverrides
        mockMigrateFn allDefs _ entity =
            fmap (fmap $ map showAlterDb) $
                return $
                    Right $
                        mockMigrateStructured mockMigrateOverrides allDefs entity
        sqlbackend =
            mkSqlBackend
                MkSqlBackendArgs
                    { connPrepare = \_ -> do
                        return
                            Statement
                                { stmtFinalize = return ()
                                , stmtReset = return ()
                                , stmtExecute = undefined
                                , stmtQuery = \_ -> return $ return ()
                                }
                    , connInsertSql = undefined
                    , connStmtMap = smap
                    , connClose = undefined
                    , connMigrateSql = mockMigrateFn
                    , connBegin = undefined
                    , connCommit = undefined
                    , connRollback = undefined
                    , connEscapeFieldName = escapeF
                    , connEscapeTableName = escapeE . getEntityDBName
                    , connEscapeRawName = escape
                    , connNoLimit = undefined
                    , connRDBMS = undefined
                    , connLimitOffset = undefined
                    , connLogFunc = undefined
                    }
        result = runReaderT $ runWriterT $ runWriterT mig
    resp <- result sqlbackend
    mapM_ TIO.putStrLn $ map snd $ snd resp

-- PostgresConf

-- | Information required to connect to a PostgreSQL database.
data PostgresConf = PostgresConf
    { pgConnStr :: ConnectionString
    , pgPoolStripes :: Int
    , pgPoolIdleTimeout :: Integer
    , pgPoolSize :: Int
    }
    deriving (Show, Read, Data)

instance FromJSON PostgresConf where
    parseJSON v = modifyFailure ("Persistent: error loading PostgreSQL conf: " ++) $
        flip (withObject "PostgresConf") v $ \o -> do
            let defaultPoolConfig = defaultConnectionPoolConfig
            database <- o .: "database"
            host <- o .: "host"
            port <- o .:? "port" .!= (5432 :: Int)
            user <- o .: "user"
            password <- o .: "password"
            poolSize <- o .:? "poolsize" .!= (connectionPoolConfigSize defaultPoolConfig)
            poolStripes <-
                o .:? "stripes" .!= (connectionPoolConfigStripes defaultPoolConfig)
            poolIdleTimeout <-
                o .:? "idleTimeout"
                    .!= (floor $ connectionPoolConfigIdleTimeout defaultPoolConfig)
            let
                cstr =
                    B8.intercalate " "
                        [ "host='" <> B8.pack host <> "'"
                        , "port=" <> B8.pack (show port)
                        , "user='" <> B8.pack user <> "'"
                        , "password='" <> B8.pack password <> "'"
                        , "dbname='" <> B8.pack database <> "'"
                        ]
            return $ PostgresConf cstr poolStripes poolIdleTimeout poolSize

instance PersistConfig PostgresConf where
    type PersistConfigBackend PostgresConf = ReaderT (WriteBackend PostgreSQLBackend)
    type PersistConfigPool PostgresConf = Pool (WriteBackend PostgreSQLBackend)
    createPoolConfig conf =
        runNoLoggingT $ createPostgresqlPipelinePool
            defaultPipelineSettings
                { pipelineConnStr  = pgConnStr conf
                , pipelinePoolSize = pgPoolSize conf
                }
    runPool _ = runSqlPool
    loadConfig = parseJSON
    applyEnv c0 = do
        env <- getEnvironment
        return $
            addUser env $
                addPass env $
                    addDatabase env $
                        addPort env $
                            addHost env c0
      where
        addParam param val c =
            c{pgConnStr = B8.concat [pgConnStr c, " ", param, "='", pgescape val, "'"]}

        pgescape = B8.pack . go
          where
            go ('\'' : rest) = '\\' : '\'' : go rest
            go ('\\' : rest) = '\\' : '\\' : go rest
            go (x : rest) = x : go rest
            go [] = []

        maybeAddParam param envvar env =
            maybe id (addParam param) $ lookup envvar env

        addHost = maybeAddParam "host" "PGHOST"
        addPort = maybeAddParam "port" "PGPORT"
        addUser = maybeAddParam "user" "PGUSER"
        addPass = maybeAddParam "password" "PGPASS"
        addDatabase = maybeAddParam "dbname" "PGDATABASE"

-- | Hooks for configuring the connection to Postgres.
data PostgresConfHooks = PostgresConfHooks
    { pgConfHooksGetServerVersion :: LibPQ.Connection -> IO (NonEmpty Word)
    , pgConfHooksAfterCreate :: LibPQ.Connection -> IO ()
    }

-- | Default settings for 'PostgresConfHooks'.
defaultPostgresConfHooks :: PostgresConfHooks
defaultPostgresConfHooks =
    PostgresConfHooks
        { pgConfHooksGetServerVersion = \conn -> do
            v <- LibPQ.serverVersion conn
            let ver = fromIntegral v
                major = ver `div` 10000
                minor = (ver `mod` 10000) `div` 100
            if ver == 0
                then return $ 9 NEL.:| [4]
                else return $ major NEL.:| [minor]
        , pgConfHooksAfterCreate = const $ pure ()
        }

-- Pipeline mode

-- | No-op: pipeline mode is always on.
--
-- In previous versions, this function entered and exited libpq pipeline mode
-- around a block of operations. Now that pipelining is automatic and always
-- active, this is the identity function. It is kept for API compatibility.
withPipeline :: (MonadIO m) => ReaderT SqlBackend m a -> ReaderT SqlBackend m a
withPipeline = id

-- | Flush all pending fire-and-forget results in the pipeline.
--
-- Forces all queued DML operations to be sent to the server and their
-- results consumed. Throws 'PipelineExecError' if any operation
-- failed. This is useful for eagerly discovering errors from
-- fire-and-forget operations (INSERT, UPDATE, DELETE) without waiting
-- for the next SELECT or COMMIT.
flushPipeline :: (MonadIO m) => ReaderT SqlBackend m ()
flushPipeline = do
    backend <- ask
    case getPipelineConn backend of
        Nothing -> return ()
        Just pc -> liftIO $ drainPending pc

-- | Execute raw SQL synchronously, returning the actual affected row count.
--
-- Unlike 'rawExecuteCount' (which returns 0 in pipeline mode because DML
-- is fire-and-forget), this function drains all pending pipeline operations,
-- sends the statement, flushes, and reads the result -- giving you the real
-- number of rows affected.
--
-- Use this when you need the count (e.g. for @deleteCount@, @updateCount@
-- semantics).
rawExecuteSync
    :: (MonadIO m)
    => Text
    -> [PersistValue]
    -> ReaderT SqlBackend m Int64
rawExecuteSync sql vals = do
    backend <- ask
    case getPipelineConn backend of
        Nothing -> return 0
        Just pc -> liftIO $ do
            drainPending pc
            let sqlBS = T.encodeUtf8 sql
                (rewrittenSQL, remainingVals) = inlineAndRewrite sqlBS vals
                params = map encodePersistValue remainingVals
            ok <- pgSendQueryParams pc rewrittenSQL params LibPQ.Binary
            unless ok $ do
                merr <- LibPQ.errorMessage (pgConn pc)
                throwIO $ PipelineExecError (fromMaybe "sendQueryParams failed" merr)
            _ <- pgSendFlushRequest pc
            pgFlush pc
            ret <- readOneQueryResult pc
            mbs <- LibPQ.cmdTuples ret
            LibPQ.unsafeFreeResult ret
            case mbs of
                Nothing -> return 0
                Just bs -> case B8.readInt bs of
                    Just (n, _) -> return (fromIntegral n)
                    Nothing -> return 0

-- | Execute raw SQL as fire-and-forget (non-flushing).
--
-- The statement is queued in the pipeline and its result is consumed at the
-- next drain point (SELECT, COMMIT, or 'flushPipeline'). Errors from this
-- statement will surface at that drain point as a 'PipelineExecError'.
--
-- This is the same behavior as 'rawExecute', but the name makes the
-- pipeline semantics explicit.
rawExecuteNoReturn
    :: (MonadIO m)
    => Text
    -> [PersistValue]
    -> ReaderT SqlBackend m ()
rawExecuteNoReturn sql vals = do
    backend <- ask
    case getPipelineConn backend of
        Nothing -> return ()
        Just pc -> liftIO $ do
            let sqlBS = T.encodeUtf8 sql
                (rewrittenSQL, remainingVals) = inlineAndRewrite sqlBS vals
                params = map encodePersistValue remainingVals
            ok <- pgSendQueryParams pc rewrittenSQL params LibPQ.Binary
            unless ok $ do
                merr <- LibPQ.errorMessage (pgConn pc)
                throwIO $ PipelineExecError (fromMaybe "sendQueryParams failed" merr)
            lazyReply <- pgRecvResult pc
            modifyIORef (pgPending pc) (lazyReply :)

-- RawPostgresqlPipeline

-- | Wrapper for persistent SqlBackends that carry the corresponding
-- libpq 'PgConn'.
data RawPostgresqlPipeline backend = RawPostgresqlPipeline
    { persistentBackend :: backend
    , rawPipelineConnection :: PgConn
    }

instance BackendCompatible (RawPostgresqlPipeline b) (RawPostgresqlPipeline b) where
    projectBackend = id

instance BackendCompatible b (RawPostgresqlPipeline b) where
    projectBackend = persistentBackend

withRawConnection
    :: (PgConn -> SqlBackend)
    -> PgConn
    -> RawPostgresqlPipeline SqlBackend
withRawConnection f pc =
    RawPostgresqlPipeline
        { persistentBackend = f pc
        , rawPipelineConnection = pc
        }

-- | Create a PostgreSQL connection pool which also exposes the
-- raw PgConn.
createRawPostgresqlPipelinePool
    :: (MonadUnliftIO m, MonadLoggerIO m)
    => PipelineSettings
    -> m (Pool (RawPostgresqlPipeline SqlBackend))
createRawPostgresqlPipelinePool settings =
    createSqlPool (\logFunc -> do
        pc <- openPgConn (pipelineFetchMode settings) (pipelineConnStr settings)
        smap <- newIORef mempty
        return $ withRawConnection (\pc' -> createBackend logFunc (pgVersion pc') smap pc') pc
        ) (pipelinePoolSize settings)

instance (PersistCore b) => PersistCore (RawPostgresqlPipeline b) where
    newtype BackendKey (RawPostgresqlPipeline b) = RawPostgresqlPipelineKey
        { unRawPostgresqlPipelineKey :: BackendKey (Compatible b (RawPostgresqlPipeline b))
        }

makeCompatibleKeyInstances [t| forall b. Compatible b (RawPostgresqlPipeline b) |]

$(pure [])

makeCompatibleInstances [t| forall b. Compatible b (RawPostgresqlPipeline b) |]
