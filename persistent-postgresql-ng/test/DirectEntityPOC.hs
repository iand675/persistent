{-# LANGUAGE AllowAmbiguousTypes #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE InstanceSigs #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}

-- | Proof-of-concept: the DirectEntity + Typeable/HRefl approach for
-- bridging the SqlBackend type-erasure gap.
--
-- Part 1 (unit tests): Mock env, compile-time + runtime verification.
-- Part 2 (integration): Real PostgreSQL query through SqlBackend using
-- rawSqlDirectCompat + DirectEntity with PgRowEnv.
module DirectEntityPOC (specs, integrationSpecs, rawSqlDirectCompatTest, PgPair (..)) where

import Control.Monad.IO.Class (MonadIO, liftIO)
import Control.Monad.Trans.Reader (ReaderT)
import Data.Int (Int64)
import Data.Proxy (Proxy (..))
import Data.Text (Text)
import qualified Data.Text as T
import Data.Typeable (Typeable)
import Type.Reflection (eqTypeRep, typeRep, (:~~:)(HRefl))
import Test.Hspec

import Database.Persist.DirectDecode
import Database.Persist.Names (FieldNameDB (..))
import Database.Persist.Sql.DirectRaw (rawSqlDirectCompat)
import Database.Persist.SqlBackend.Internal (SqlBackend)
import Database.Persist.Postgresql.Internal.DirectDecode (PgRowEnv (..))

---------------------------------------------------------------------------
-- Mock env for unit tests
---------------------------------------------------------------------------

data MockEnv = MockEnv
    { mockRow :: !Int
    , mockData :: ![(Text, Text)]
    }

instance FieldDecode MockEnv Text where
    prepareField _env name _col _onErr onOk =
        onOk $ FieldRunner $ \env' _onErr' onOk' ->
            case lookup (unFieldNameDB name) (mockData env') of
                Just t  -> onOk' t
                Nothing -> onOk' "<missing>"

---------------------------------------------------------------------------
-- Test record with MockEnv support
---------------------------------------------------------------------------

data TestUser = TestUser
    { testUserName :: !Text
    , testUserCity :: !Text
    } deriving (Eq, Show)

instance FromRow MockEnv TestUser where
    rowReader = TestUser
        <$> nextField (FieldNameDB "name")
        <*> nextField (FieldNameDB "city")

    prepareRow env ctr onErr onOk = do
        col0 <- advanceCounter ctr
        prepareField @MockEnv @Text env (FieldNameDB "name") col0 onErr $ \rName -> do
            col1 <- advanceCounter ctr
            prepareField @MockEnv @Text env (FieldNameDB "city") col1 onErr $ \rCity ->
                onOk $ RowDecoder $ \env' onErr' onOk' ->
                    runField rName env' onErr' $ \n ->
                        runField rCity env' onErr' $ \c ->
                            onOk' (TestUser n c)

instance DirectEntity TestUser where
    lookupDirectDecoder :: forall env. Typeable env
        => Proxy env -> Maybe (RowDecoder env TestUser)
    lookupDirectDecoder _ =
        case eqTypeRep (typeRep @env) (typeRep @MockEnv) of
            Just HRefl -> Just $ RowDecoder $ \env' onErr' onOk' -> do
                ctr <- newCounter
                prepareRow env' ctr onErr' $ \decoder ->
                    runRowDecoder decoder env' onErr' onOk'
            Nothing -> Nothing

---------------------------------------------------------------------------
-- A record for the real PgRowEnv integration test
---------------------------------------------------------------------------

data PgPair = PgPair
    { pgPairName :: !Text
    , pgPairAge  :: !Int64
    } deriving (Eq, Show)

instance FromRow PgRowEnv PgPair where
    rowReader = PgPair
        <$> nextField (FieldNameDB "name")
        <*> nextField (FieldNameDB "age")

    prepareRow env ctr onErr onOk = do
        col0 <- advanceCounter ctr
        prepareField @PgRowEnv @Text env (FieldNameDB "name") col0 onErr $ \rName -> do
            col1 <- advanceCounter ctr
            prepareField @PgRowEnv @Int64 env (FieldNameDB "age") col1 onErr $ \rAge ->
                onOk $ RowDecoder $ \env' onErr' onOk' ->
                    runField rName env' onErr' $ \n ->
                        runField rAge env' onErr' $ \a ->
                            onOk' (PgPair n a)

instance DirectEntity PgPair where
    lookupDirectDecoder :: forall env. Typeable env
        => Proxy env -> Maybe (RowDecoder env PgPair)
    lookupDirectDecoder _ =
        case eqTypeRep (typeRep @env) (typeRep @PgRowEnv) of
            Just HRefl -> Just $ RowDecoder $ \env' onErr' onOk' -> do
                ctr <- newCounter
                prepareRow env' ctr onErr' $ \decoder ->
                    runRowDecoder decoder env' onErr' onOk'
            Nothing -> Nothing

---------------------------------------------------------------------------
-- Unit tests (no database needed)
---------------------------------------------------------------------------

specs :: Spec
specs = describe "DirectEntity / SqlBackend bridge (unit)" $ do
    it "lookupDirectDecoder returns Just for matching env" $ do
        let mDecoder = lookupDirectDecoder @TestUser (Proxy @MockEnv)
        case mDecoder of
            Nothing -> expectationFailure "expected Just"
            Just _  -> pure ()

    it "lookupDirectDecoder returns Nothing for non-matching env" $ do
        let mDecoder = lookupDirectDecoder @TestUser (Proxy @PgRowEnv)
        case mDecoder of
            Nothing -> pure ()
            Just _  -> expectationFailure "expected Nothing"

    it "end-to-end mock: decode through existential" $ do
        let rows =
                [ MockEnv 0 [("name", "Alice"), ("city", "NYC")]
                , MockEnv 1 [("name", "Bob"),   ("city", "SF")]
                ]
        case lookupDirectDecoder @TestUser (Proxy @MockEnv) of
            Nothing -> expectationFailure "expected Just"
            Just decoder -> do
                let onErr e = fail (T.unpack e)
                results <- mapM (\env -> runRowDecoderCPS decoder env onErr pure) rows
                results `shouldBe`
                    [ TestUser "Alice" "NYC"
                    , TestUser "Bob"   "SF"
                    ]

    it "PgPair: lookupDirectDecoder returns Just for PgRowEnv" $ do
        let mDecoder = lookupDirectDecoder @PgPair (Proxy @PgRowEnv)
        case mDecoder of
            Nothing -> expectationFailure "expected Just"
            Just _  -> pure ()

---------------------------------------------------------------------------
-- Integration tests (require PostgreSQL)
---------------------------------------------------------------------------

-- | Run inside a SqlPersistT from the test harness.
integrationSpecs :: Spec
integrationSpecs = describe "DirectEntity / SqlBackend bridge (integration)" $
    pure ()

-- | The actual integration test action, run inside SqlPersistT by main.hs.
--
-- Executes a raw SQL query through 'rawSqlDirectCompat' which uses:
-- 1. connDirectQueryCap on SqlBackend (existential PgRowEnv)
-- 2. DirectEntity PgPair (eqTypeRep recovers PgRowEnv)
-- 3. RowDecoder applied to real PGresult rows
rawSqlDirectCompatTest
    :: (MonadIO m)
    => ReaderT SqlBackend m (Maybe [PgPair])
rawSqlDirectCompatTest = do
    -- Use a CTE to avoid needing a real table
    rawSqlDirectCompat
        "SELECT name, age FROM (VALUES ('Alice'::text, 30::int8), ('Bob'::text, 25::int8)) AS t(name, age)"
        []
