{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE ExistentialQuantification #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE StandaloneDeriving #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE TypeOperators #-}
{-# LANGUAGE UndecidableInstances #-}
{-# OPTIONS_GHC -Wno-unused-top-binds #-}

import PgPipelineInit

import Data.Aeson
import qualified Data.ByteString as BS
import Data.Fixed
import Data.IntMap (IntMap)
import qualified Data.Text as T
import Data.Time
import Test.QuickCheck

import qualified ArrayAggTest
import qualified BinaryRoundTripSpec
import qualified DirectDecodeSpec
import qualified DirectEntityPOC
import qualified CompositeTest
import qualified CustomConstraintTest
import qualified CustomPersistFieldTest
import qualified CustomPrimaryKeyReferenceTest
import qualified DataTypeTest
import qualified EmbedOrderTest
import qualified EmbedTest
import qualified EmptyEntityTest
import qualified EquivalentTypeTestPostgres
import qualified ForeignKey
import qualified GeneratedColumnTestSQL
import qualified HtmlTest
import qualified ImplicitUuidSpec
import qualified InCollapseSpec
import qualified JSONTest
import qualified LargeNumberTest
import qualified LongIdentifierTest
import qualified MaxLenTest
import qualified MaybeFieldDefsTest
import qualified MigrationColumnLengthTest
import qualified MigrationOnlyTest
import qualified MigrationReferenceSpec
import qualified MigrationSpec
import qualified MigrationTest
import qualified MpsCustomPrefixTest
import qualified MpsNoPrefixTest
import qualified PersistUniqueTest
import qualified PersistentTest
import qualified PgPipelineIntervalTest
import qualified PipelineDeferralSpec
import qualified PipelineModeSpec
import qualified PipelineRegressionSpec
import qualified PlaceholderSpec
import qualified PrimaryTest
import qualified RawSqlTest
import qualified ReadWriteTest
import qualified Recursive
import qualified RenameTest
import qualified SumTypeTest
import qualified TransactionLevelTest
import qualified TreeTest
import qualified TypeLitFieldDefsTest
import qualified UniqueTest
import qualified UpsertTest
import qualified UpsertWhere

type Tuple = (,)

-- Test lower case names
share
    [mkPersist persistSettings, mkMigrate "dataTypeMigrate"]
    [persistLowerCase|
DataTypeTable no-json
    text Text
    textMaxLen Text maxlen=100
    bytes ByteString
    bytesTextTuple (Tuple ByteString Text)
    bytesMaxLen ByteString maxlen=100
    int Int
    intList [Int]
    intMap (IntMap Int)
    double Double
    bool Bool
    day Day
    pico Pico
    time TimeOfDay
    utc UTCTime
    jsonb Value
|]

instance Arbitrary DataTypeTable where
    arbitrary =
        DataTypeTable
            <$> arbText -- text
            <*> (T.take 100 <$> arbText) -- textManLen
            <*> arbitrary -- bytes
            <*> liftA2 (,) arbitrary arbText -- bytesTextTuple
            <*> (BS.take 100 <$> arbitrary) -- bytesMaxLen
            <*> arbitrary -- int
            <*> arbitrary -- intList
            <*> arbitrary -- intMap
            <*> arbitrary -- double
            <*> arbitrary -- bool
            <*> arbitrary -- day
            <*> arbitrary -- pico
            <*> (arbitrary) -- utc
            <*> (truncateUTCTime =<< arbitrary) -- utc
            <*> fmap getValue arbitrary -- value

setup :: (MonadIO m) => Migration -> ReaderT SqlBackend m ()
setup migration = do
    printMigration migration
    runMigrationUnsafe migration

-- | All fetch modes to test.  FetchChunked uses a small chunk size to
-- exercise the multi-result loop even on small result sets.
allFetchModes :: [(String, FetchMode)]
allFetchModes =
    [ ("FetchAll",       FetchAll)
    , ("FetchSingleRow", FetchSingleRow)
    , ("FetchChunked 2", FetchChunked 2)
    ]

main :: IO ()
main = do
    -- Pure tests run first (no database required)
    hspec $ do
        PlaceholderSpec.specs
        InCollapseSpec.specs
        BinaryRoundTripSpec.specs
        DirectDecodeSpec.specs
        DirectEntityPOC.specs

    -- Database tests require PostgreSQL
    -- Migrations run once under FetchAll (DDL doesn't use row fetch modes)
    runConn $ do
        mapM_
            setup
            [ PersistentTest.testMigrate
            , PersistentTest.noPrefixMigrate
            , PersistentTest.customPrefixMigrate
            , PersistentTest.treeMigrate
            , EmbedTest.embedMigrate
            , EmbedOrderTest.embedOrderMigrate
            , LargeNumberTest.numberMigrate
            , UniqueTest.uniqueMigrate
            , MaxLenTest.maxlenMigrate
            , MaybeFieldDefsTest.maybeFieldDefMigrate
            , TypeLitFieldDefsTest.typeLitFieldDefsMigrate
            , Recursive.recursiveMigrate
            , CompositeTest.compositeMigrate
            , TreeTest.treeMigrate
            , PersistUniqueTest.migration
            , RenameTest.migration
            , CustomPersistFieldTest.customFieldMigrate
            , PrimaryTest.migration
            , CustomPrimaryKeyReferenceTest.migration
            , MigrationColumnLengthTest.migration
            , TransactionLevelTest.migration
            , LongIdentifierTest.migration
            , ForeignKey.compositeMigrate
            , MigrationTest.migrationMigrate
            , PgPipelineIntervalTest.pgIntervalMigrate
            , UpsertWhere.upsertWhereMigrate
            , ImplicitUuidSpec.implicitUuidMigrate
            ]
        PersistentTest.cleanDB
        ForeignKey.cleanDB

    -- Run database tests for each fetch mode
    forM_ allFetchModes $ \(modeName, mode) -> do
        -- Clean up between mode runs to prevent test isolation issues
        runConnWith mode $ do
            PersistentTest.cleanDB
            ForeignKey.cleanDB
        let run = runConnAssertWith mode
        hspec $ describe modeName $ do
            -- Pipeline-specific tests
            PipelineModeSpec.specsWith mode
            PipelineDeferralSpec.specs
            PgPipelineIntervalTest.specs
            PipelineRegressionSpec.specs

            -- DirectEntity integration: rawSqlDirectCompat through SqlBackend
            DirectEntityPOC.integrationSpecs
            describe "rawSqlDirectCompat through SqlBackend" $ do
                it "decodes rows via DirectEntity + PgRowEnv" $ run $ do
                    result <- DirectEntityPOC.rawSqlDirectCompatTest
                    liftIO $ result `shouldBe` Just
                        [ DirectEntityPOC.PgPair (T.pack "Alice") 30
                        , DirectEntityPOC.PgPair (T.pack "Bob") 25
                        ]

            -- Postgres-specific tests
            ImplicitUuidSpec.spec
            MigrationReferenceSpec.spec
            MigrationSpec.spec
            EquivalentTypeTestPostgres.specs
            JSONTest.specs
            CustomConstraintTest.specs
            UpsertWhere.specs
            ArrayAggTest.specs

            -- Shared persistent-test suite
            RenameTest.specsWith run
            DataTypeTest.specsWith
                run
                (Just (runMigrationSilent dataTypeMigrate))
                [ TestFn "text" dataTypeTableText
                , TestFn "textMaxLen" dataTypeTableTextMaxLen
                , TestFn "bytes" dataTypeTableBytes
                , TestFn "bytesTextTuple" dataTypeTableBytesTextTuple
                , TestFn "bytesMaxLen" dataTypeTableBytesMaxLen
                , TestFn "int" dataTypeTableInt
                , TestFn "intList" dataTypeTableIntList
                , TestFn "intMap" dataTypeTableIntMap
                , TestFn "bool" dataTypeTableBool
                , TestFn "day" dataTypeTableDay
                , TestFn "time" (DataTypeTest.roundTime . dataTypeTableTime)
                , TestFn "utc" (DataTypeTest.roundUTCTime . dataTypeTableUtc)
                , TestFn "jsonb" dataTypeTableJsonb
                ]
                [("pico", dataTypeTablePico)]
                dataTypeTableDouble
            HtmlTest.specsWith
                run
                (Just (runMigrationSilent HtmlTest.htmlMigrate))

            EmbedTest.specsWith run
            EmbedOrderTest.specsWith run
            LargeNumberTest.specsWith run
            ForeignKey.specsWith run
            UniqueTest.specsWith run
            MaxLenTest.specsWith run
            MaybeFieldDefsTest.specsWith run
            TypeLitFieldDefsTest.specsWith run
            Recursive.specsWith run
            SumTypeTest.specsWith
                run
                (Just (runMigrationSilent SumTypeTest.sumTypeMigrate))
            MigrationTest.specsWith run
            MigrationOnlyTest.specsWith
                run
                ( Just $
                    runMigrationSilent MigrationOnlyTest.migrateAll1
                        >> runMigrationSilent MigrationOnlyTest.migrateAll2
                )
            PersistentTest.specsWith run
            ReadWriteTest.specsWith run
            PersistentTest.filterOrSpecs run
            RawSqlTest.specsWith run
            UpsertTest.specsWith
                run
                UpsertTest.Don'tUpdateNull
                UpsertTest.UpsertPreserveOldKey

            MpsNoPrefixTest.specsWith run
            MpsCustomPrefixTest.specsWith run
            EmptyEntityTest.specsWith
                run
                (Just (runMigrationSilent EmptyEntityTest.migration))
            CompositeTest.specsWith run
            TreeTest.specsWith run
            PersistUniqueTest.specsWith run
            PrimaryTest.specsWith run
            CustomPersistFieldTest.specsWith run
            CustomPrimaryKeyReferenceTest.specsWith run
            MigrationColumnLengthTest.specsWith run
            TransactionLevelTest.specsWith run
            LongIdentifierTest.specsWith run
            GeneratedColumnTestSQL.specsWith run
