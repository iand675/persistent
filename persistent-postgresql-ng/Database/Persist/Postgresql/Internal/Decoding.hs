{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE ViewPatterns #-}

-- | Decode binary result columns from PostgreSQL into 'PersistValue'.
--
-- Replaces the @getGetter@/@builtinGetters@ from the existing
-- @persistent-postgresql@ package, using @postgresql-binary@ decoders
-- directly instead of going through @postgresql-simple@.
module Database.Persist.Postgresql.Internal.Decoding
    ( decodePersistValue
    ) where

import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import Data.Int (Int16, Int32, Int64)
import Data.Maybe (fromMaybe)
import Control.Monad (replicateM)
import Data.Word (Word8)
import Data.Scientific (Scientific)
import Data.Text (Text)
import Data.Time (localTimeToUTC, utc)
import qualified Database.PostgreSQL.LibPQ as LibPQ
import Database.Persist.Sql (PersistValue (..))
import qualified PostgreSQL.Binary.Decoding as PD

import Database.Persist.Postgresql.Internal.PgType

-- | Decode a binary column value from PostgreSQL into a 'PersistValue'.
--
-- If the value is @Nothing@, returns @PersistNull@.
-- Otherwise, dispatches on the column OID to the appropriate decoder.
-- Falls back to @PersistLiteralEscaped@ for unknown OIDs.
decodePersistValue :: LibPQ.Oid -> Maybe ByteString -> Either Text PersistValue
decodePersistValue _ Nothing = Right PersistNull
decodePersistValue (fromOid -> pt) (Just bs) = decodeByType pt bs

-- | Decode based on classified 'PgType'.
decodeByType :: PgType -> ByteString -> Either Text PersistValue

-- Scalar types
decodeByType (Scalar PgBool)        bs = PersistBool <$> run PD.bool bs
decodeByType (Scalar PgBytea)       bs = PersistByteString <$> run PD.bytea_strict bs
decodeByType (Scalar PgChar)        bs = PersistText <$> run PD.text_strict bs
decodeByType (Scalar PgName)        bs = PersistText <$> run PD.text_strict bs
decodeByType (Scalar PgInt8)        bs = PersistInt64 <$> run (PD.int :: PD.Value Int64) bs
decodeByType (Scalar PgInt2)        bs = PersistInt64 . fromIntegral <$> run (PD.int :: PD.Value Int16) bs
decodeByType (Scalar PgInt4)        bs = PersistInt64 . fromIntegral <$> run (PD.int :: PD.Value Int32) bs
decodeByType (Scalar PgText)        bs = PersistText <$> run PD.text_strict bs
decodeByType (Scalar PgXml)         bs = PersistByteString <$> run PD.bytea_strict bs
decodeByType (Scalar PgFloat4)      bs = PersistDouble . realToFrac <$> run PD.float4 bs
decodeByType (Scalar PgFloat8)      bs = PersistDouble <$> run PD.float8 bs
decodeByType (Scalar PgMoney)       bs = PersistRational . fromIntegral <$> run (PD.int :: PD.Value Int64) bs
decodeByType (Scalar PgBpchar)      bs = PersistText <$> run PD.text_strict bs
decodeByType (Scalar PgVarchar)     bs = PersistText <$> run PD.text_strict bs
decodeByType (Scalar PgDate)        bs = PersistDay <$> run PD.date bs
decodeByType (Scalar PgTime)        bs = PersistTimeOfDay <$> run PD.time_int bs
decodeByType (Scalar PgTimestamp)   bs = PersistUTCTime . localTimeToUTC utc <$> run PD.timestamp_int bs
decodeByType (Scalar PgTimestamptz) bs = PersistUTCTime <$> run PD.timestamptz_int bs
decodeByType (Scalar PgInterval)    bs = PersistRational . toRational <$> run PD.interval_int bs
decodeByType (Scalar PgBit)         bs = PersistByteString <$> run PD.bytea_strict bs
decodeByType (Scalar PgVarbit)      bs = PersistByteString <$> run PD.bytea_strict bs
decodeByType (Scalar PgNumeric)     bs = decodeNumeric bs
decodeByType (Scalar PgVoid)        _  = Right PersistNull
decodeByType (Scalar PgJson)        bs = PersistByteString <$> run PD.bytea_strict bs
decodeByType (Scalar PgJsonb)       bs = PersistByteString <$> decodeJsonb bs
decodeByType (Scalar PgUnknown)     bs = PersistByteString <$> run PD.bytea_strict bs
decodeByType (Scalar PgUuid)        bs = do
    raw <- run PD.bytea_strict bs
    Right $ PersistLiteralEscaped (uuidBytesToText raw)

-- Array types
decodeByType (Array PgBool)        bs = decodeArray (PersistBool <$> PD.bool) bs
decodeByType (Array PgBytea)       bs = decodeArray (PersistByteString <$> PD.bytea_strict) bs
decodeByType (Array PgChar)        bs = decodeArray (PersistText <$> PD.text_strict) bs
decodeByType (Array PgName)        bs = decodeArray (PersistText <$> PD.text_strict) bs
decodeByType (Array PgInt8)        bs = decodeArray (PersistInt64 <$> (PD.int :: PD.Value Int64)) bs
decodeByType (Array PgInt2)        bs = decodeArray (PersistInt64 . fromIntegral <$> (PD.int :: PD.Value Int16)) bs
decodeByType (Array PgInt4)        bs = decodeArray (PersistInt64 . fromIntegral <$> (PD.int :: PD.Value Int32)) bs
decodeByType (Array PgText)        bs = decodeArray (PersistText <$> PD.text_strict) bs
decodeByType (Array PgXml)         bs = decodeArray (PersistByteString <$> PD.bytea_strict) bs
decodeByType (Array PgFloat4)      bs = decodeArray (PersistDouble . realToFrac <$> PD.float4) bs
decodeByType (Array PgFloat8)      bs = decodeArray (PersistDouble <$> PD.float8) bs
decodeByType (Array PgTimestamp)   bs = decodeArray (PersistUTCTime . localTimeToUTC utc <$> PD.timestamp_int) bs
decodeByType (Array PgTimestamptz) bs = decodeArray (PersistUTCTime <$> PD.timestamptz_int) bs
decodeByType (Array PgDate)        bs = decodeArray (PersistDay <$> PD.date) bs
decodeByType (Array PgTime)        bs = decodeArray (PersistTimeOfDay <$> PD.time_int) bs
decodeByType (Array PgMoney)       bs = decodeArray (PersistRational . fromIntegral <$> (PD.int :: PD.Value Int64)) bs
decodeByType (Array PgBpchar)      bs = decodeArray (PersistText <$> PD.text_strict) bs
decodeByType (Array PgVarchar)     bs = decodeArray (PersistText <$> PD.text_strict) bs
decodeByType (Array PgInterval)    bs = decodeArray (PersistRational . toRational <$> PD.interval_int) bs
decodeByType (Array PgBit)         bs = decodeArray (PersistByteString <$> PD.bytea_strict) bs
decodeByType (Array PgVarbit)      bs = decodeArray (PersistByteString <$> PD.bytea_strict) bs
decodeByType (Array PgNumeric)     bs = decodeArrayNumeric bs
decodeByType (Array PgJson)        bs = decodeArray (PersistByteString <$> PD.bytea_strict) bs
decodeByType (Array PgJsonb)       bs = decodeArray (PersistByteString <$> PD.bytea_strict) bs
decodeByType (Array PgUuid)        bs = decodeArray (PersistLiteralEscaped . uuidBytesToText <$> PD.bytea_strict) bs

-- Unhandled array element types fall through to raw bytes
decodeByType (Array PgVoid)        bs = Right $ PersistLiteralEscaped bs
decodeByType (Array PgUnknown)     bs = Right $ PersistLiteralEscaped bs

-- User-defined types: return raw bytes (callers should use the direct path)
decodeByType (Composite _ _)       bs = Right $ PersistLiteralEscaped bs
decodeByType (CompositeArray _)    bs = Right $ PersistLiteralEscaped bs
decodeByType (Enum _ _)            bs = PersistText <$> run PD.text_strict bs
decodeByType (EnumArray _)         bs = decodeArray (PersistText <$> PD.text_strict) bs

-- Unrecognized OID: return raw bytes
decodeByType (Unrecognized _)      bs = Right $ PersistLiteralEscaped bs

run :: PD.Value a -> ByteString -> Either Text a
run = PD.valueParser

decodeNumeric :: ByteString -> Either Text PersistValue
decodeNumeric bs = do
    sci <- run PD.numeric bs
    Right $ PersistRational (toRational (sci :: Scientific))

-- | Decode JSONB binary format. The binary format has a 1-byte version prefix
-- that @jsonb_bytes@ strips for us.
decodeJsonb :: ByteString -> Either Text ByteString
decodeJsonb = PD.valueParser (PD.jsonb_bytes Right)

decodeArray :: PD.Value PersistValue -> ByteString -> Either Text PersistValue
decodeArray elemDecoder bs =
    PersistList . map nullable <$>
        run (PD.array (PD.dimensionArray replicateM (PD.nullableValueArray elemDecoder))) bs
  where
    nullable = fromMaybe PersistNull

decodeArrayNumeric :: ByteString -> Either Text PersistValue
decodeArrayNumeric bs =
    PersistList . map nullable <$>
        run (PD.array (PD.dimensionArray replicateM (PD.nullableValueArray numDecoder))) bs
  where
    numDecoder = do
        sci <- PD.numeric
        pure $ PersistRational (toRational (sci :: Scientific))
    nullable = fromMaybe PersistNull

-- | Convert 16 raw UUID bytes to the text representation
-- "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx" as a ByteString.
uuidBytesToText :: ByteString -> ByteString
uuidBytesToText raw
    | BS.length raw /= 16 = raw
    | otherwise = BS.pack $ concat
        [ hexBytes 0 4, [0x2D]
        , hexBytes 4 2, [0x2D]
        , hexBytes 6 2, [0x2D]
        , hexBytes 8 2, [0x2D]
        , hexBytes 10 6
        ]
  where
    hexBytes offset count =
        concatMap byteToHex [BS.index raw (offset + i) | i <- [0 .. count - 1]]
    byteToHex :: Word8 -> [Word8]
    byteToHex b = [hexNibble (b `div` 16), hexNibble (b `mod` 16)]
    hexNibble :: Word8 -> Word8
    hexNibble n
        | n < 10    = 0x30 + n
        | otherwise = 0x61 + n - 10
