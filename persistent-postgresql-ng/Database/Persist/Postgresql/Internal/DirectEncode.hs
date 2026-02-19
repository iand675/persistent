{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | Direct parameter encoding for PostgreSQL, bypassing 'PersistValue'.
--
-- Each Haskell type is encoded directly to the binary wire format that
-- @libpq@ expects, using @postgresql-binary@ encoders. No intermediate
-- 'PersistValue' wrapper is allocated.
--
-- 'PgParam' is an unpacked ADT: 'PgNull' for SQL NULL,
-- 'PgValue' for a typed value with OID, payload, and format.
module Database.Persist.Postgresql.Internal.DirectEncode
    ( -- * Parameter type
      PgParam (..)
    , pgParamToLibPQ
      -- * Re-export for convenience
    , module Database.Persist.DirectEncode
    ) where

import Data.ByteString (ByteString)
import Data.Int (Int16, Int32, Int64)
import Data.Scientific (Scientific, fromRationalRepetendUnlimited)
import Data.Text (Text)
import qualified Data.Text.Encoding as T
import Data.Time (Day, TimeOfDay, UTCTime)
import Data.Word (Word32)
import qualified Database.PostgreSQL.LibPQ as LibPQ
import qualified PostgreSQL.Binary.Encoding as PE

import Database.Persist (PersistValue (..), listToJSON, mapToJSON)
import Database.Persist.DirectEncode
import Database.Persist.Postgresql.Internal.Encoding (encodePersistValue)
import Database.Persist.Postgresql.Internal.PgType
import Database.Persist.Types (LiteralType (..))

-- | A PostgreSQL query parameter in binary wire format.
--
-- Unpacked ADT to avoid the boxing overhead of
-- @Maybe (Oid, ByteString, Format)@.
data PgParam
    = PgNull
    | PgValue
        {-# UNPACK #-} !LibPQ.Oid
        !ByteString
        !LibPQ.Format

-- | Convert to the representation that @libpq@ expects.
pgParamToLibPQ :: PgParam -> Maybe (LibPQ.Oid, ByteString, LibPQ.Format)
pgParamToLibPQ PgNull = Nothing
pgParamToLibPQ (PgValue oid bs fmt) = Just (oid, bs, fmt)
{-# INLINE pgParamToLibPQ #-}

bin :: PgScalar -> PE.Encoding -> PgParam
bin s enc = PgValue (scalarOid s) (PE.encodingBytes enc) LibPQ.Binary
{-# INLINE bin #-}

-- Scalar types

instance FieldEncode PgParam Bool where
    encodeField = bin PgBool . PE.bool
    {-# INLINE encodeField #-}

instance FieldEncode PgParam Int16 where
    encodeField = bin PgInt2 . PE.int2_int16
    {-# INLINE encodeField #-}

instance FieldEncode PgParam Int32 where
    encodeField = bin PgInt4 . PE.int4_int32
    {-# INLINE encodeField #-}

instance FieldEncode PgParam Int64 where
    encodeField = bin PgInt8 . PE.int8_int64
    {-# INLINE encodeField #-}

instance FieldEncode PgParam Int where
    encodeField i
        | i >= fromIntegral (minBound :: Int32)
          && i <= fromIntegral (maxBound :: Int32)
        = bin PgInt4 (PE.int4_int32 (fromIntegral i))
        | otherwise
        = bin PgInt8 (PE.int8_int64 (fromIntegral i))
    {-# INLINE encodeField #-}

instance FieldEncode PgParam Double where
    encodeField = bin PgFloat8 . PE.float8
    {-# INLINE encodeField #-}

instance FieldEncode PgParam Scientific where
    encodeField = bin PgNumeric . PE.numeric
    {-# INLINE encodeField #-}

instance FieldEncode PgParam Rational where
    encodeField r =
        let (sci, _) = fromRationalRepetendUnlimited r
        in bin PgNumeric (PE.numeric sci)
    {-# INLINE encodeField #-}

instance FieldEncode PgParam Text where
    encodeField = bin PgText . PE.text_strict
    {-# INLINE encodeField #-}

instance FieldEncode PgParam ByteString where
    encodeField = bin PgBytea . PE.bytea_strict
    {-# INLINE encodeField #-}

instance FieldEncode PgParam Day where
    encodeField = bin PgDate . PE.date
    {-# INLINE encodeField #-}

instance FieldEncode PgParam TimeOfDay where
    encodeField = bin PgTime . PE.time_int
    {-# INLINE encodeField #-}

instance FieldEncode PgParam UTCTime where
    encodeField = bin PgTimestamptz . PE.timestamptz_int
    {-# INLINE encodeField #-}

-- Nullable wrapper: Nothing becomes SQL NULL

instance FieldEncode PgParam a => FieldEncode PgParam (Maybe a) where
    encodeField Nothing  = PgNull
    encodeField (Just a) = encodeField a
    {-# INLINE encodeField #-}

-- | Backward-compatibility instance: encode a 'PersistValue' directly.
-- Converts through the existing 'encodePersistValue' function.
instance FieldEncode PgParam PersistValue where
    encodeField pv = case encodePersistValue pv of
        Nothing            -> PgNull
        Just (oid, bs, fmt) -> PgValue oid bs fmt
    {-# INLINE encodeField #-}

-- Array encoding for = ANY($1) patterns

instance FieldEncode PgParam [PersistValue] where
    encodeField xs = encodeAsArray xs

-- | Encode a list of 'PersistValue' as a native PostgreSQL array.
-- Reuses the logic from "Database.Persist.Postgresql.Internal.Encoding".
encodeAsArray :: [PersistValue] -> PgParam
encodeAsArray xs =
    case inferElementType xs of
        Just (elemOidW, arrOid, encElem) ->
            let encoding = PE.array_foldable elemOidW encElem xs
            in PgValue arrOid (PE.encodingBytes encoding) LibPQ.Binary
        Nothing ->
            PgValue (LibPQ.Oid 0) "{}" LibPQ.Text

inferElementType
    :: [PersistValue]
    -> Maybe (Word32, LibPQ.Oid, PersistValue -> Maybe PE.Encoding)
inferElementType = go
  where
    go [] = Nothing
    go (PersistNull : rest) = go rest
    go (PersistInt64 _ : _)      = arrayEnc PgInt8 encInt
    go (PersistText _ : _)       = arrayEnc PgText encText
    go (PersistBool _ : _)       = arrayEnc PgBool encBool
    go (PersistDouble _ : _)     = arrayEnc PgFloat8 encDouble
    go (PersistByteString _ : _) = arrayEnc PgBytea encBytea
    go (PersistDay _ : _)        = arrayEnc PgDate encDay
    go (PersistTimeOfDay _ : _)  = arrayEnc PgTime encTime
    go (PersistUTCTime _ : _)    = arrayEnc PgTimestamptz encTimestamptz
    go (PersistRational _ : _)   = arrayEnc PgNumeric encNumeric
    go _ = Nothing

    arrayEnc
        :: PgScalar
        -> (PersistValue -> Maybe PE.Encoding)
        -> Maybe (Word32, LibPQ.Oid, PersistValue -> Maybe PE.Encoding)
    arrayEnc s enc = do
        arrOid <- arrayOid s
        pure (scalarOidWord32 s, arrOid, enc)

    encInt (PersistInt64 i) = Just (PE.int8_int64 i)
    encInt PersistNull = Nothing
    encInt _ = Nothing

    encText (PersistText t) = Just (PE.text_strict t)
    encText PersistNull = Nothing
    encText _ = Nothing

    encBool (PersistBool b) = Just (PE.bool b)
    encBool PersistNull = Nothing
    encBool _ = Nothing

    encDouble (PersistDouble d) = Just (PE.float8 d)
    encDouble PersistNull = Nothing
    encDouble _ = Nothing

    encBytea (PersistByteString bs) = Just (PE.bytea_strict bs)
    encBytea PersistNull = Nothing
    encBytea _ = Nothing

    encDay (PersistDay d) = Just (PE.date d)
    encDay PersistNull = Nothing
    encDay _ = Nothing

    encTime (PersistTimeOfDay t) = Just (PE.time_int t)
    encTime PersistNull = Nothing
    encTime _ = Nothing

    encTimestamptz (PersistUTCTime t) = Just (PE.timestamptz_int t)
    encTimestamptz PersistNull = Nothing
    encTimestamptz _ = Nothing

    encNumeric (PersistRational r) =
        let (sci :: Scientific, _) = fromRationalRepetendUnlimited r
        in Just (PE.numeric sci)
    encNumeric PersistNull = Nothing
    encNumeric _ = Nothing
