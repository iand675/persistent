{-# LANGUAGE AllowAmbiguousTypes #-}
{-# LANGUAGE MagicHash #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE FunctionalDependencies #-}
{-# LANGUAGE DefaultSignatures #-}
{-# LANGUAGE UnboxedTuples #-}

-- | Direct row decoding without 'PersistValue' intermediaries.
--
-- This module provides a backend-agnostic framework for decoding database
-- rows directly into Haskell types, inspired by @hasql@'s @Row@ decoder.
-- Instead of the traditional path:
--
-- > raw bytes  →  PersistValue  →  [PersistValue]  →  fromPersistValues  →  record
--
-- the direct path is:
--
-- > raw bytes  →  FieldRunner per column  →  record
--
-- 'FieldDecode' is split into a prepare step (inspects column metadata
-- once per result set) and a run step ('FieldRunner', called per row).
-- Both 'RowReader' and 'FieldRunner' use continuation-passing style so
-- the success path allocates zero 'Either' constructors.
module Database.Persist.DirectDecode
    ( -- * Row reader monad
      RowReader (..)
    , runRowReader
    , runRowReaderCPS
      -- * Unboxed column counter
    , Counter
    , newCounter
    , readCounter
    , advanceCounter
      -- * Field decoding (prepare / run split)
    , FieldDecode (..)
    , FieldRunner (..)
    , nextField
    , prepareNextField
      -- * Prepared row decoder
    , RowDecoder (..)
    , runRowDecoderCPS
      -- * Entity-level decoding
    , FromRow (..)
      -- * SqlBackend bridge
    , DirectEntity (..)
    ) where

import Data.Proxy (Proxy)
import Data.Text (Text)
import Data.Typeable (Typeable)
import GHC.Exts (MutableByteArray#, RealWorld)
import GHC.IO (IO (..))
import GHC.Int (Int (..))
import GHC.Prim (readIntArray#, writeIntArray#, newByteArray#, (+#))

import Database.Persist.Names (FieldNameDB (..))

-- | An unboxed mutable counter backed by a 'MutableByteArray#'.
-- Avoids the boxing overhead of @IORef Int@ on every column advance.
data Counter = Counter (MutableByteArray# RealWorld)

-- | Create a new 'Counter' initialized to 0.
newCounter :: IO Counter
newCounter = IO $ \s0 ->
    case newByteArray# 8# s0 of
        (# s1, arr #) ->
            case writeIntArray# arr 0# 0# s1 of
                s2 -> (# s2, Counter arr #)

-- | Read the current value.
readCounter :: Counter -> IO Int
readCounter (Counter arr) = IO $ \s ->
    case readIntArray# arr 0# s of
        (# s', i #) -> (# s', I# i #)
{-# INLINE readCounter #-}

-- | Read the current value and advance by 1, returning the pre-advance value.
advanceCounter :: Counter -> IO Int
advanceCounter (Counter arr) = IO $ \s0 ->
    case readIntArray# arr 0# s0 of
        (# s1, i #) ->
            case writeIntArray# arr 0# (i +# 1#) s1 of
                s2 -> (# s2, I# i #)
{-# INLINE advanceCounter #-}

-- | A stateful column-cursor monad for reading fields from a row.
--
-- Uses continuation-passing style internally: the success path never
-- allocates an 'Either' constructor.
--
-- @env@ is a backend-specific environment (e.g. a @PGresult@ wrapper for
-- PostgreSQL, or an @sqlite3_stmt@ for SQLite).
newtype RowReader env a = RowReader
    { unRowReader
        :: forall r. env -> Counter
        -> (Text -> IO r)   -- on error
        -> (a -> IO r)      -- on success
        -> IO r
    }

-- | Run a 'RowReader', materializing the result as 'Either'.
runRowReader :: RowReader env a -> env -> Counter -> IO (Either Text a)
runRowReader (RowReader f) env ctr =
    f env ctr (pure . Left) (pure . Right)

-- | Run a 'RowReader' in CPS.  Zero 'Either' allocation.
runRowReaderCPS
    :: RowReader env a -> env -> Counter
    -> (Text -> IO r)  -- ^ on error
    -> (a -> IO r)     -- ^ on success
    -> IO r
runRowReaderCPS (RowReader f) env ctr onErr onOk = f env ctr onErr onOk
{-# INLINE runRowReaderCPS #-}

instance Functor (RowReader env) where
    fmap f (RowReader g) = RowReader $ \env ctr onErr onOk ->
        g env ctr onErr (onOk . f)
    {-# INLINE fmap #-}

instance Applicative (RowReader env) where
    pure a = RowReader $ \_ _ _ onOk -> onOk a
    {-# INLINE pure #-}
    RowReader ff <*> RowReader fa = RowReader $ \env ctr onErr onOk ->
        ff env ctr onErr $ \f ->
            fa env ctr onErr $ \a ->
                onOk (f a)
    {-# INLINE (<*>) #-}

instance Monad (RowReader env) where
    RowReader ma >>= k = RowReader $ \env ctr onErr onOk ->
        ma env ctr onErr $ \a ->
            unRowReader (k a) env ctr onErr onOk
    {-# INLINE (>>=) #-}

-- | The product of 'prepareField'.  A closure that already knows which
-- decoder to use for a particular column, so per-row execution does not
-- need to re-dispatch on column type metadata.
newtype FieldRunner env a = FieldRunner
    { runField
        :: forall r. env
        -> (Text -> IO r)  -- on error
        -> (a -> IO r)     -- on success
        -> IO r
    }

-- | Backend-specific field decoding, split into prepare and run.
--
-- 'prepareField' inspects column metadata once per result set (e.g. the
-- OID for PostgreSQL, the column type for SQLite) and returns a
-- 'FieldRunner' that has already resolved which decoder to use.  The
-- 'FieldRunner' is then called on every row without branching on column
-- type.
--
-- The 'FieldNameDB' parameter is for document stores (MongoDB, Redis)
-- that look up fields by name.  SQL backends use the 'Int' column index.
class FieldDecode env a where
    prepareField
        :: env -> FieldNameDB -> Int
        -> (Text -> IO r)           -- ^ on error
        -> (FieldRunner env a -> IO r)  -- ^ on success (receives the runner)
        -> IO r

-- | Read the next field from the row, advancing the column cursor.
--
-- Calls 'prepareField' and immediately applies the resulting 'FieldRunner'.
-- For the prepare-once path, use 'prepareRow' instead.
nextField :: FieldDecode env a => FieldNameDB -> RowReader env a
nextField name = RowReader $ \env ctr onErr onOk -> do
    col <- advanceCounter ctr
    prepareField env name col onErr $ \runner ->
        runField runner env onErr onOk
{-# INLINE nextField #-}

-- | Prepare a field decoder without executing it.
--
-- Returns the 'FieldRunner' as a value so it can be captured in a
-- 'RowDecoder' closure and reused across rows.  Used inside
-- 'prepareRow' implementations.
prepareNextField :: FieldDecode env a => FieldNameDB -> RowReader env (FieldRunner env a)
prepareNextField name = RowReader $ \env ctr onErr onOk -> do
    col <- advanceCounter ctr
    prepareField env name col onErr onOk
{-# INLINE prepareNextField #-}

-- | A prepared row decoder.
--
-- Produced by 'prepareRow', this captures the 'FieldRunner's resolved
-- during preparation so per-row execution skips all 'prepareField'
-- calls.  No column counter is needed since column positions are baked
-- into the captured runners.
newtype RowDecoder env a = RowDecoder
    { runRowDecoder
        :: forall r. env
        -> (Text -> IO r)  -- on error
        -> (a -> IO r)     -- on success
        -> IO r
    }

-- | Run a 'RowDecoder' in CPS.
runRowDecoderCPS
    :: RowDecoder env a -> env
    -> (Text -> IO r)
    -> (a -> IO r)
    -> IO r
runRowDecoderCPS (RowDecoder f) env onErr onOk = f env onErr onOk
{-# INLINE runRowDecoderCPS #-}

-- | Decode a complete row into a Haskell record.
--
-- Instances are generated by Template Haskell alongside 'PersistEntity'.
--
-- 'prepareRow' runs 'prepareField' for each column once per result set,
-- producing a 'RowDecoder' that reuses the resolved 'FieldRunner's on
-- every subsequent row.  The default implementation falls back to
-- 'rowReader' (calling 'prepareField' per row).
class FromRow env a where
    rowReader :: RowReader env a

    prepareRow
        :: env -> Counter
        -> (Text -> IO r)
        -> (RowDecoder env a -> IO r)
        -> IO r
    prepareRow _env _ctr _onErr onOk =
        onOk $ RowDecoder $ \env' onErr' onOk' -> do
            ctr' <- newCounter
            unRowReader rowReader env' ctr' onErr' onOk'

-- Stock tuple instances for composing 'FromRow' decoders.

instance (FromRow env a, FromRow env b) => FromRow env (a, b) where
    rowReader = (,) <$> rowReader <*> rowReader
    prepareRow env ctr onErr onOk =
        prepareRow @env @a env ctr onErr $ \da ->
            prepareRow @env @b env ctr onErr $ \db ->
                onOk $ RowDecoder $ \env' onErr' onOk' ->
                    runRowDecoder da env' onErr' $ \va ->
                        runRowDecoder db env' onErr' $ \vb ->
                            onOk' (va, vb)

instance (FromRow env a, FromRow env b, FromRow env c) => FromRow env (a, b, c) where
    rowReader = (,,) <$> rowReader <*> rowReader <*> rowReader
    prepareRow env ctr onErr onOk =
        prepareRow @env @a env ctr onErr $ \da ->
            prepareRow @env @b env ctr onErr $ \db ->
                prepareRow @env @c env ctr onErr $ \dc ->
                    onOk $ RowDecoder $ \env' onErr' onOk' ->
                        runRowDecoder da env' onErr' $ \va ->
                            runRowDecoder db env' onErr' $ \vb ->
                                runRowDecoder dc env' onErr' $ \vc ->
                                    onOk' (va, vb, vc)

instance (FromRow env a, FromRow env b, FromRow env c, FromRow env d) => FromRow env (a, b, c, d) where
    rowReader = (,,,) <$> rowReader <*> rowReader <*> rowReader <*> rowReader
    prepareRow env ctr onErr onOk =
        prepareRow @env @a env ctr onErr $ \da ->
            prepareRow @env @b env ctr onErr $ \db ->
                prepareRow @env @c env ctr onErr $ \dc ->
                    prepareRow @env @d env ctr onErr $ \dd ->
                        onOk $ RowDecoder $ \env' onErr' onOk' ->
                            runRowDecoder da env' onErr' $ \va ->
                                runRowDecoder db env' onErr' $ \vb ->
                                    runRowDecoder dc env' onErr' $ \vc ->
                                        runRowDecoder dd env' onErr' $ \vd ->
                                            onOk' (va, vb, vc, vd)

instance (FromRow env a, FromRow env b, FromRow env c, FromRow env d, FromRow env e) => FromRow env (a, b, c, d, e) where
    rowReader = (,,,,) <$> rowReader <*> rowReader <*> rowReader <*> rowReader <*> rowReader
    prepareRow env ctr onErr onOk =
        prepareRow @env @a env ctr onErr $ \da ->
            prepareRow @env @b env ctr onErr $ \db ->
                prepareRow @env @c env ctr onErr $ \dc ->
                    prepareRow @env @d env ctr onErr $ \dd ->
                        prepareRow @env @e env ctr onErr $ \de ->
                            onOk $ RowDecoder $ \env' onErr' onOk' ->
                                runRowDecoder da env' onErr' $ \va ->
                                    runRowDecoder db env' onErr' $ \vb ->
                                        runRowDecoder dc env' onErr' $ \vc ->
                                            runRowDecoder dd env' onErr' $ \vd ->
                                                runRowDecoder de env' onErr' $ \ve ->
                                                    onOk' (va, vb, vc, vd, ve)

---------------------------------------------------------------------------
-- DirectEntity: SqlBackend bridge via Typeable
---------------------------------------------------------------------------

-- | Entities that can advertise which @env@ types they support for
-- direct decoding.
--
-- Used by the 'SqlBackend' bridge: 'SqlBackend' stores a
-- 'DirectQueryCap' that existentially hides the concrete @env@.  At
-- the call site, 'lookupDirectDecoder' tests the hidden @env@ via
-- @eqTypeRep@ and produces a 'RowDecoder' if the entity supports it.
--
-- TH generates instances alongside 'FromRow'.  The default returns
-- 'Nothing' for all @env@ types (no direct-path support through
-- 'SqlBackend').
class DirectEntity a where
    lookupDirectDecoder
        :: Typeable env
        => Proxy env -> Maybe (RowDecoder env a)
    lookupDirectDecoder _ = Nothing

-- Stock tuple instances
instance (DirectEntity a, DirectEntity b) => DirectEntity (a, b) where
    lookupDirectDecoder proxy = do
        da <- lookupDirectDecoder @a proxy
        db <- lookupDirectDecoder @b proxy
        pure $ RowDecoder $ \env onErr onOk ->
            runRowDecoder da env onErr $ \va ->
                runRowDecoder db env onErr $ \vb ->
                    onOk (va, vb)
