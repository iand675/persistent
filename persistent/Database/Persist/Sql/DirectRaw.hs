{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeFamilies #-}

-- | Direct-decode variants of raw query functions.
--
-- These bypass 'PersistValue' entirely on both the parameter encoding
-- and result decoding sides.
--
-- Parameters are encoded via 'FieldEncode' / 'ParamBuilder' directly
-- to the backend's native parameter format. Results are decoded via
-- 'FromRow' directly from the backend's row environment.
module Database.Persist.Sql.DirectRaw
    ( -- * Direct query execution
      HasDirectQuery (..)
    , rawQueryDirect
    , rawSqlDirect
      -- * PersistValue compatibility wrappers
    , rawQueryDirectPV
    , rawSqlDirectPV
      -- * SqlBackend bridge
    , rawSqlDirectCompat
    ) where

import Control.Exception (throwIO)
import Control.Monad.IO.Class (MonadIO, liftIO)
import Control.Monad.Reader (ReaderT, ask)
import Data.Acquire (Acquire, with)
import Data.Conduit
import qualified Data.Conduit.List as CL
import Data.Text (Text)
import qualified Data.Vector as V

import Data.Proxy (Proxy (..))
import Database.Persist (PersistException (..), PersistValue)
import Database.Persist.DirectDecode
    ( FromRow (..), DirectEntity (..), RowDecoder (..)
    , newCounter, runRowReaderCPS, runRowDecoderCPS )
import Database.Persist.DirectEncode (FieldEncode, ParamBuilder, buildParams, writeParam)
import Database.Persist.SqlBackend.Internal (SqlBackend (..), DirectQueryCap (..))

-- | Backends that support direct-decode queries implement this class.
--
-- The associated types are:
--
-- * 'Env' -- the backend-specific row environment used for decoding
--   (e.g. a @PGresult@ wrapper for PostgreSQL).
--
-- * 'Param' -- the backend-specific encoded parameter type
--   (e.g. @Maybe (Oid, ByteString, Format)@ for PostgreSQL).
class HasDirectQuery backend where
    type Env backend
    type Param backend
    directQuerySource
        :: MonadIO m
        => backend
        -> Text                       -- ^ SQL
        -> V.Vector (Param backend)   -- ^ Encoded parameters
        -> Acquire (ConduitM () (Env backend) m ())

-- | Streaming direct-decode query with typed parameters.
--
-- Uses 'prepareRow' to resolve all 'FieldRunner's once from the first
-- row's metadata, then applies the prepared 'RowDecoder' to every row.
--
-- Parameters are built via 'writeParam':
--
-- @
-- rawQueryDirect
--     "SELECT * FROM users WHERE age > $1 AND name LIKE $2"
--     (writeParam (18 :: Int) <> writeParam ("A%" :: Text))
-- @
rawQueryDirect
    :: forall a backend m1 m2
     . (FromRow (Env backend) a, HasDirectQuery backend, MonadIO m1, MonadIO m2)
    => Text
    -> ParamBuilder (Param backend)
    -> ReaderT backend m1 (Acquire (ConduitM () a m2 ()))
rawQueryDirect sql paramBuilder = do
    backend <- ask
    let params = buildParams paramBuilder
        acq = directQuerySource backend sql params
    pure $ fmap (.| decodeWithPrepare) acq
  where
    decodeWithPrepare :: MonadIO m => ConduitM (Env backend) a m ()
    decodeWithPrepare = do
        mFirst <- await
        case mFirst of
            Nothing -> return ()
            Just firstEnv -> do
                ctr <- liftIO newCounter
                decoder <- liftIO $ prepareRow firstEnv ctr
                    (throwIO . PersistMarshalError)
                    pure
                val <- liftIO $ runRowDecoderCPS decoder firstEnv
                    (throwIO . PersistMarshalError)
                    pure
                yield val
                awaitForever $ \env -> do
                    v <- liftIO $ runRowDecoderCPS decoder env
                        (throwIO . PersistMarshalError)
                        pure
                    yield v

-- | List-returning direct-decode query with typed parameters.
rawSqlDirect
    :: forall a backend m
     . (FromRow (Env backend) a, HasDirectQuery backend, MonadIO m)
    => Text
    -> ParamBuilder (Param backend)
    -> ReaderT backend m [a]
rawSqlDirect sql paramBuilder = do
    backend <- ask
    let params = buildParams paramBuilder
        acq = directQuerySource backend sql params
    liftIO $ with acq $ \src ->
        runConduit $ src .| decodeWithPrepare .| CL.consume
  where
    decodeWithPrepare :: ConduitM (Env backend) a IO ()
    decodeWithPrepare = do
        mFirst <- await
        case mFirst of
            Nothing -> return ()
            Just firstEnv -> do
                ctr <- liftIO newCounter
                decoder <- liftIO $ prepareRow firstEnv ctr
                    (throwIO . PersistMarshalError)
                    pure
                val <- liftIO $ runRowDecoderCPS decoder firstEnv
                    (throwIO . PersistMarshalError)
                    pure
                yield val
                awaitForever $ \env -> do
                    v <- liftIO $ runRowDecoderCPS decoder env
                        (throwIO . PersistMarshalError)
                        pure
                    yield v

-- | Streaming direct-decode query accepting 'PersistValue' parameters.
--
-- This is a backward-compatibility wrapper. Each 'PersistValue' is
-- encoded via the backend's 'FieldEncode' instance for 'PersistValue'.
rawQueryDirectPV
    :: forall a backend m1 m2
     . ( FromRow (Env backend) a, HasDirectQuery backend
       , FieldEncode (Param backend) PersistValue
       , MonadIO m1, MonadIO m2 )
    => Text
    -> [PersistValue]
    -> ReaderT backend m1 (Acquire (ConduitM () a m2 ()))
rawQueryDirectPV sql pvs =
    rawQueryDirect sql (foldMap writeParam pvs)

-- | List-returning direct-decode query accepting 'PersistValue' parameters.
--
-- This is a backward-compatibility wrapper. Each 'PersistValue' is
-- encoded via the backend's 'FieldEncode' instance for 'PersistValue'.
rawSqlDirectPV
    :: forall a backend m
     . ( FromRow (Env backend) a, HasDirectQuery backend
       , FieldEncode (Param backend) PersistValue
       , MonadIO m )
    => Text
    -> [PersistValue]
    -> ReaderT backend m [a]
rawSqlDirectPV sql pvs =
    rawSqlDirect sql (foldMap writeParam pvs)

---------------------------------------------------------------------------
-- SqlBackend bridge
---------------------------------------------------------------------------

-- | List-returning query that works through 'SqlBackend' using
-- 'DirectEntity' to recover the concrete @env@ type.
--
-- When the backend has populated 'connDirectQueryCap' and the entity
-- supports the backend's @env@ (via 'lookupDirectDecoder'), this
-- decodes directly.  Otherwise it returns 'Nothing' and the caller
-- should fall back to the 'PersistValue' path.
rawSqlDirectCompat
    :: forall a m. (DirectEntity a, MonadIO m)
    => Text
    -> [PersistValue]
    -> ReaderT SqlBackend m (Maybe [a])
rawSqlDirectCompat sql pvs = do
    backend <- ask
    case connDirectQueryCap backend of
        Nothing -> pure Nothing
        Just (MkDirectQueryCap (proxy :: Proxy env) queryFn) ->
            case lookupDirectDecoder @a proxy of
                Nothing -> pure Nothing
                Just decoder -> liftIO $ Just <$> queryFn decoder sql pvs
