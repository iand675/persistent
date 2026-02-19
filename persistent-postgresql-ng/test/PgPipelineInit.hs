{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# OPTIONS_GHC -fno-warn-orphans #-}

module PgPipelineInit
    ( runConn
    , runConn_
    , runConnAssert
    , runConnWith
    , runConnWith_
    , runConnAssertWith
    , FetchMode (..)
    , MonadIO
    , persistSettings
    , MkPersistSettings (..)
    , BackendKey (..)
    , GenerateKey (..)
    -- re-exports
    , module Control.Monad.Trans.Reader
    , module Control.Monad
    , module Database.Persist.Sql
    , module Database.Persist.SqlBackend
    , module Database.Persist
    , module Database.Persist.Sql.Raw.QQ
    , module Init
    , module Test.Hspec
    , module Test.Hspec.Expectations.Lifted
    , module Test.HUnit
    , AValue (..)
    , BS.ByteString
    , Int32
    , Int64
    , liftIO
    , mkPersist
    , migrateModels
    , mkMigrate
    , share
    , sqlSettings
    , persistLowerCase
    , persistUpperCase
    , mkEntityDefList
    , setImplicitIdDef
    , SomeException
    , Text
    , TestFn (..)
    , LoggingT
    , ResourceT
    , UUID (..)
    , sqlSettingsUuid
    ) where

import Init
    ( GenerateKey (..)
    , MonadFail
    , RunDb
    , TestFn (..)
    , UUID (..)
    , arbText
    , asIO
    , assertEmpty
    , assertNotEmpty
    , assertNotEqual
    , isTravis
    , liftA2
    , sqlSettingsUuid
    , truncateTimeOfDay
    , truncateToMicro
    , truncateUTCTime
    , (==@)
    , (@/=)
    , (@==)
    )

-- re-exports
import Control.Exception (SomeException)
import Control.Monad (forM_, liftM, replicateM, void, when)
import Control.Monad.Trans.Reader
import Data.Aeson (FromJSON, ToJSON, Value (..), object)
import qualified Data.Text.Encoding as TE
import Database.Persist.Postgresql.JSON ()
import Database.Persist.Sql.Raw.QQ
import Database.Persist.SqlBackend
import Database.Persist.TH
    ( MkPersistSettings (..)
    , migrateModels
    , mkEntityDefList
    , mkMigrate
    , mkPersist
    , persistLowerCase
    , persistUpperCase
    , setImplicitIdDef
    , share
    , sqlSettings
    )
import Test.Hspec
    ( Arg
    , Spec
    , SpecWith
    , afterAll_
    , before
    , beforeAll
    , before_
    , describe
    , fdescribe
    , fit
    , hspec
    , it
    )
import Test.Hspec.Expectations.Lifted
import Test.QuickCheck.Instances ()
import UnliftIO

-- testing
import Test.HUnit (Assertion, assertBool, assertFailure, (@=?), (@?=))
import Test.QuickCheck

import Control.Monad (unless, (>=>))
import Control.Monad.IO.Unlift (MonadUnliftIO)
import Control.Monad.Logger
import Control.Monad.Trans.Resource (ResourceT, runResourceT)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as B8
import qualified Data.HashMap.Strict as HM
import Data.Int (Int32, Int64)
import Data.Maybe (fromMaybe)
import Data.Monoid ((<>))
import Data.Text (Text)
import Data.Vector (Vector)
import System.Environment (getEnvironment, lookupEnv)
import System.Log.FastLogger (fromLogStr)

import Database.Persist
import Database.Persist.Postgresql.Pipeline
import Database.Persist.Sql
import Database.Persist.TH ()

_debugOn :: Bool
_debugOn = False

dockerPg :: IO (Maybe BS.ByteString)
dockerPg = do
    env <- liftIO getEnvironment
    return $ case lookup "POSTGRES_NAME" env of
        Just _name -> Just "postgres"
        _ -> Nothing

persistSettings :: MkPersistSettings
persistSettings = sqlSettings{mpsGeneric = True}

-- | Run with default 'FetchAll' mode.
runConn :: (MonadUnliftIO m) => SqlPersistT (LoggingT m) t -> m ()
runConn f = runConn_ f >>= const (return ())

-- | Run with default 'FetchAll' mode, returning the result.
runConn_ :: (MonadUnliftIO m) => SqlPersistT (LoggingT m) t -> m t
runConn_ = runConnWith_ FetchAll

-- | Run with the given 'FetchMode', discarding the result.
runConnWith :: (MonadUnliftIO m) => FetchMode -> SqlPersistT (LoggingT m) t -> m ()
runConnWith mode f = runConnWith_ mode f >>= const (return ())

-- | Run with the given 'FetchMode', returning the result.
runConnWith_ :: (MonadUnliftIO m) => FetchMode -> SqlPersistT (LoggingT m) t -> m t
runConnWith_ fetchMode f = do
    travis <- liftIO isTravis
    let
        debugPrint = not travis && _debugOn
        printDebug = if debugPrint then print . fromLogStr else void . return
        poolSize = 1
    connString <-
        if travis
            then do
                pure
                    "host=localhost port=5432 user=perstest password=perstest dbname=persistent"
            else do
                host <- fromMaybe "localhost" <$> liftIO dockerPg
                port <- fromMaybe "5432" <$> liftIO (lookupEnv "PGPORT")
                mpass <- liftIO (lookupEnv "PGPASSWORD")
                let passFragment = case mpass of
                        Just pw -> " password=" <> B8.pack pw
                        Nothing -> ""
                pure ("host=" <> host <> " port=" <> B8.pack port <> " user=postgres" <> passFragment <> " dbname=test")

    flip runLoggingT (\_ _ _ s -> printDebug s) $ do
        logInfoN (if travis then "Running in CI" else "CI not detected")
        let settings = defaultPipelineSettings
                { pipelineFetchMode = fetchMode
                , pipelineConnStr   = connString
                , pipelinePoolSize  = poolSize
                }
            go = withPostgresqlPipelinePool settings $ runSqlPool (withBaseBackend f)
        -- Retry on connection failure, same as persistent-postgresql
        eres <- try go
        case eres of
            Left (err :: SomeException) -> do
                eres' <- try go
                case eres' of
                    Left (err' :: SomeException) ->
                        if show err == show err'
                            then throwIO err
                            else throwIO err'
                    Right a ->
                        pure a
            Right a ->
                pure a

-- | Default mode assertion runner.
runConnAssert :: SqlPersistT (LoggingT (ResourceT IO)) () -> Assertion
runConnAssert = runConnAssertWith FetchAll

-- | Assertion runner parameterized by 'FetchMode'.
runConnAssertWith :: FetchMode -> SqlPersistT (LoggingT (ResourceT IO)) () -> Assertion
runConnAssertWith mode actions = do
    runResourceT $ runConnWith mode $ actions >> transactionUndo

newtype AValue = AValue {getValue :: Value}

-- Need a specialized Arbitrary instance
instance Arbitrary AValue where
    arbitrary =
        AValue
            <$> frequency
                [ (1, pure Null)
                , (1, Bool <$> arbitrary)
                , (2, Number <$> arbitrary)
                , (2, String <$> arbText)
                , (3, Array <$> limitIt 4 (fmap (fmap getValue) arbitrary))
                , (3, object <$> arbObject)
                ]
      where
        limitIt :: Int -> Gen a -> Gen a
        limitIt i x = sized $ \n -> do
            let
                m = if n > i then i else n
            resize m x
        arbObject =
            limitIt 4
                $ listOf
                    . liftA2 (,) arbText
                $ limitIt 4 (fmap getValue arbitrary)
