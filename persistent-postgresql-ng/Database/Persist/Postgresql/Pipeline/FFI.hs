{-# LANGUAGE PatternSynonyms #-}

-- | Additional libpq FFI bindings for features not yet in @postgresql-libpq@.
--
-- Provides:
--
-- * 'setChunkedRowsMode' — PG17's @PQsetChunkedRowsMode@, with a
--   compile-time stub when headers are pre-17.
-- * 'hasChunkedRowsSupport' — runtime check for chunked mode availability.
-- * 'rawResultStatusInt' — raw @ExecStatus@ as 'CInt', bypassing the
--   @postgresql-libpq@ enum which throws on unknown values (e.g.
--   @PGRES_TUPLES_CHUNK@).
-- * Pattern synonyms for the raw @ExecStatus@ integer constants.
module Database.Persist.Postgresql.Pipeline.FFI
    ( -- * Chunked rows mode (PG17+)
      setChunkedRowsMode
    , hasChunkedRowsSupport
      -- * Raw result status
    , rawResultStatusInt
      -- * Raw ExecStatus constants
    , pattern PGRES_EMPTY_QUERY
    , pattern PGRES_COMMAND_OK
    , pattern PGRES_TUPLES_OK
    , pattern PGRES_COPY_OUT
    , pattern PGRES_COPY_IN
    , pattern PGRES_BAD_RESPONSE
    , pattern PGRES_NONFATAL_ERROR
    , pattern PGRES_FATAL_ERROR
    , pattern PGRES_COPY_BOTH
    , pattern PGRES_SINGLE_TUPLE
    , pattern PGRES_PIPELINE_SYNC
    , pattern PGRES_PIPELINE_ABORTED
    , pattern PGRES_TUPLES_CHUNK
    ) where

import Foreign.C.Types (CInt (..))
import Foreign.ForeignPtr (ForeignPtr, withForeignPtr)
import Foreign.Ptr (Ptr)
import Unsafe.Coerce (unsafeCoerce)

import Database.PostgreSQL.LibPQ.Internal (PGconn, withConn)
import qualified Database.PostgreSQL.LibPQ as LibPQ

-------------------------------------------------------------------------------
-- Foreign imports from cbits/hs_libpq_extra.c
-------------------------------------------------------------------------------

foreign import ccall unsafe "hs_PQsetChunkedRowsMode"
    c_setChunkedRowsMode :: Ptr PGconn -> CInt -> IO CInt

foreign import ccall unsafe "hs_has_chunked_rows_support"
    c_hasChunkedRowsSupport :: IO CInt

-- | Phantom type tag matching the C @PGresult@ struct.  We declare our
-- own rather than reusing the one from @postgresql-libpq@ (which is not
-- exported).
data PGresult

foreign import ccall unsafe "hs_PQresultStatusRaw"
    c_resultStatusRaw :: Ptr PGresult -> IO CInt

-------------------------------------------------------------------------------
-- Haskell wrappers
-------------------------------------------------------------------------------

-- | Activate chunked row retrieval for the query that was just sent via
-- @sendQueryParams@.  Must be called immediately after sending, before
-- any other operation on the connection.
--
-- Returns 'True' on success, 'False' if the mode could not be set
-- (e.g. libpq < 17, or wrong call timing).
setChunkedRowsMode :: LibPQ.Connection -> Int -> IO Bool
setChunkedRowsMode conn chunkSize =
    withConn conn $ \ptr -> do
        rc <- c_setChunkedRowsMode ptr (fromIntegral chunkSize)
        return (rc == 1)

-- | 'True' if the linked libpq supports @PQsetChunkedRowsMode@ (PG17+).
-- Cached at first call; safe to call repeatedly.
hasChunkedRowsSupport :: IO Bool
hasChunkedRowsSupport = do
    rc <- c_hasChunkedRowsSupport
    return (rc == 1)

-- | Get the raw @ExecStatus@ integer from a 'LibPQ.Result'.
--
-- This bypasses @LibPQ.resultStatus@ which calls @fail@ on status codes
-- it doesn't recognise (e.g. @PGRES_TUPLES_CHUNK@ = 12 on older
-- @postgresql-libpq@ builds).
--
-- __Safety__: 'LibPQ.Result' is a @newtype@ around @ForeignPtr PGresult@.
-- We use 'unsafeCoerce' to extract the 'ForeignPtr' without the
-- constructor being in scope.  This is safe because:
--
-- * The representation is guaranteed by @postgresql-libpq@'s source.
-- * 'withForeignPtr' keeps the pointer alive for the duration of the call.
-- * The C function is a pure read with no side effects.
rawResultStatusInt :: LibPQ.Result -> IO CInt
rawResultStatusInt result =
    withForeignPtr (unsafeCoerce result :: ForeignPtr PGresult) c_resultStatusRaw

-------------------------------------------------------------------------------
-- Raw ExecStatus constants
--
-- These mirror the C enum ExecStatusType.  Values 0–11 are stable across
-- all supported PostgreSQL versions; 12 (PGRES_TUPLES_CHUNK) was added
-- in PG17.
-------------------------------------------------------------------------------

pattern PGRES_EMPTY_QUERY :: CInt
pattern PGRES_EMPTY_QUERY = 0

pattern PGRES_COMMAND_OK :: CInt
pattern PGRES_COMMAND_OK = 1

pattern PGRES_TUPLES_OK :: CInt
pattern PGRES_TUPLES_OK = 2

pattern PGRES_COPY_OUT :: CInt
pattern PGRES_COPY_OUT = 3

pattern PGRES_COPY_IN :: CInt
pattern PGRES_COPY_IN = 4

pattern PGRES_BAD_RESPONSE :: CInt
pattern PGRES_BAD_RESPONSE = 5

pattern PGRES_NONFATAL_ERROR :: CInt
pattern PGRES_NONFATAL_ERROR = 6

pattern PGRES_FATAL_ERROR :: CInt
pattern PGRES_FATAL_ERROR = 7

pattern PGRES_COPY_BOTH :: CInt
pattern PGRES_COPY_BOTH = 8

pattern PGRES_SINGLE_TUPLE :: CInt
pattern PGRES_SINGLE_TUPLE = 9

pattern PGRES_PIPELINE_SYNC :: CInt
pattern PGRES_PIPELINE_SYNC = 10

pattern PGRES_PIPELINE_ABORTED :: CInt
pattern PGRES_PIPELINE_ABORTED = 11

-- | Chunked tuple result (PG17+).  Each @PGresult@ contains up to N rows
-- as specified by @PQsetChunkedRowsMode@.
pattern PGRES_TUPLES_CHUNK :: CInt
pattern PGRES_TUPLES_CHUNK = 12
