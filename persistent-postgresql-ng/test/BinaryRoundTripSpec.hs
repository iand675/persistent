{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | Pure round-trip tests for binary encoding/decoding of PersistValues.
module BinaryRoundTripSpec (specs) where

import Test.Hspec
import Data.ByteString (ByteString)
import Data.Int (Int64)
import Data.Text (Text)
import Data.Time
import qualified Database.PostgreSQL.LibPQ as LibPQ
import Database.Persist (PersistValue (..))
import Database.Persist.Postgresql.Internal.Encoding (encodePersistValue)
import Database.Persist.Postgresql.Internal.Decoding (decodePersistValue)

-- | Encode a value then decode it, verifying round-trip equality.
roundTrip :: PersistValue -> Either Text PersistValue
roundTrip pv = case encodePersistValue pv of
    Nothing -> Right PersistNull
    Just (oid, bs, _fmt) -> decodePersistValue oid (Just bs)

specs :: Spec
specs = describe "Binary round-trip" $ do
    describe "scalar types" $ do
        it "PersistNull" $ do
            roundTrip PersistNull `shouldBe` Right PersistNull

        it "PersistBool True" $ do
            roundTrip (PersistBool True) `shouldBe` Right (PersistBool True)

        it "PersistBool False" $ do
            roundTrip (PersistBool False) `shouldBe` Right (PersistBool False)

        it "PersistInt64" $ do
            roundTrip (PersistInt64 42) `shouldBe` Right (PersistInt64 42)

        it "PersistInt64 negative" $ do
            roundTrip (PersistInt64 (-9999)) `shouldBe` Right (PersistInt64 (-9999))

        it "PersistInt64 max" $ do
            roundTrip (PersistInt64 maxBound) `shouldBe` Right (PersistInt64 maxBound)

        it "PersistDouble" $ do
            roundTrip (PersistDouble 3.14) `shouldBe` Right (PersistDouble 3.14)

        it "PersistText" $ do
            roundTrip (PersistText "hello") `shouldBe` Right (PersistText "hello")

        it "PersistText empty" $ do
            roundTrip (PersistText "") `shouldBe` Right (PersistText "")

        it "PersistText unicode" $ do
            roundTrip (PersistText "\x1F600\x00E9") `shouldBe` Right (PersistText "\x1F600\x00E9")

        it "PersistByteString" $ do
            roundTrip (PersistByteString "bytes\x00\xff")
                `shouldBe` Right (PersistByteString "bytes\x00\xff")

        it "PersistDay" $ do
            let d = fromGregorian 2024 6 15
            roundTrip (PersistDay d) `shouldBe` Right (PersistDay d)

        it "PersistTimeOfDay" $ do
            let t = TimeOfDay 14 30 0
            roundTrip (PersistTimeOfDay t) `shouldBe` Right (PersistTimeOfDay t)

        it "PersistUTCTime" $ do
            let t = UTCTime (fromGregorian 2024 6 15) (12 * 3600 + 30 * 60)
            roundTrip (PersistUTCTime t) `shouldBe` Right (PersistUTCTime t)

        it "PersistRational" $ do
            -- Rational -> numeric -> Rational round-trip
            let r = 355 / 113  -- approximation of pi
            case roundTrip (PersistRational r) of
                Right (PersistRational r') ->
                    -- numeric has finite precision, so we check approximate equality
                    abs (fromRational (r - r') :: Double) `shouldSatisfy` (< 1e-10)
                other -> expectationFailure $ "Expected PersistRational, got: " ++ show other

        it "PersistRational integer" $ do
            roundTrip (PersistRational 42) `shouldBe` Right (PersistRational 42)

    describe "PersistList (JSON text for storage)" $ do
        it "PersistList encodes with OID 0 (unknown)" $ do
            let val = PersistList [PersistInt64 1, PersistInt64 2, PersistInt64 3]
            case encodePersistValue val of
                Just (oid, _, _) ->
                    oid `shouldBe` LibPQ.Oid 0  -- unknown, PG infers from column
                Nothing -> expectationFailure "Expected Just for PersistList encoding"

        it "PersistList empty encodes with OID 0" $ do
            let val = PersistList []
            case encodePersistValue val of
                Just (oid, _, _) ->
                    oid `shouldBe` LibPQ.Oid 0  -- unknown, PG infers from column
                Nothing -> expectationFailure "Expected Just for empty PersistList encoding"

    describe "PersistArray (native PostgreSQL arrays)" $ do
        it "PersistArray of Int64" $ do
            let val = PersistArray [PersistInt64 1, PersistInt64 2, PersistInt64 3]
            case encodePersistValue val of
                Just (oid, _, _) -> do
                    oid `shouldBe` LibPQ.Oid 1016  -- int8[]
                    case roundTrip val of
                        Right (PersistList xs) ->
                            xs `shouldBe` [PersistInt64 1, PersistInt64 2, PersistInt64 3]
                        other -> expectationFailure $ "Expected PersistList, got: " ++ show other
                Nothing -> expectationFailure "Expected Just for array encoding"

        it "PersistArray of Text" $ do
            let val = PersistArray [PersistText "hello", PersistText "world"]
            case encodePersistValue val of
                Just (oid, _, _) -> do
                    oid `shouldBe` LibPQ.Oid 1009  -- text[]
                    case roundTrip val of
                        Right (PersistList xs) ->
                            xs `shouldBe` [PersistText "hello", PersistText "world"]
                        other -> expectationFailure $ "Expected PersistList, got: " ++ show other
                Nothing -> expectationFailure "Expected Just for array encoding"

        it "PersistArray of Bool" $ do
            let val = PersistArray [PersistBool True, PersistBool False]
            case encodePersistValue val of
                Just (oid, _, _) ->
                    oid `shouldBe` LibPQ.Oid 1000  -- bool[]
                Nothing -> expectationFailure "Expected Just for array encoding"

        it "PersistArray of Double" $ do
            let val = PersistArray [PersistDouble 1.5, PersistDouble 2.5]
            case encodePersistValue val of
                Just (oid, _, _) ->
                    oid `shouldBe` LibPQ.Oid 1022  -- float8[]
                Nothing -> expectationFailure "Expected Just for array encoding"

        it "PersistArray with nulls" $ do
            let val = PersistArray [PersistInt64 1, PersistNull, PersistInt64 3]
            case encodePersistValue val of
                Just (oid, _, _) -> do
                    oid `shouldBe` LibPQ.Oid 1016  -- int8[]
                    case roundTrip val of
                        Right (PersistList xs) ->
                            xs `shouldBe` [PersistInt64 1, PersistNull, PersistInt64 3]
                        other -> expectationFailure $ "Expected PersistList, got: " ++ show other
                Nothing -> expectationFailure "Expected Just for array encoding"

        it "PersistArray empty encodes with OID 0" $ do
            let val = PersistArray []
            case encodePersistValue val of
                Just (oid, _, _) ->
                    oid `shouldBe` LibPQ.Oid 0  -- unknown, PG infers from column
                Nothing -> expectationFailure "Expected Just for empty array encoding"
