{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | Encode 'PersistValue' to binary parameters for @LibPQ.execParams@.
--
-- Replaces the @P@ newtype and @ToField@ instance from the existing
-- @persistent-postgresql@ package, using @postgresql-binary@ encoders
-- directly instead of going through @postgresql-simple@.
--
-- 'PersistList' and 'PersistArray' are encoded as native PostgreSQL arrays
-- (not JSONB), with element type inferred from the first non-null element.
module Database.Persist.Postgresql.Internal.Encoding
    ( encodePersistValue
    ) where

import Data.ByteString (ByteString)
import Data.Int (Int32)
import Data.Scientific (Scientific, fromRationalRepetendUnlimited)
import qualified Data.Text.Encoding as T
import Data.Word (Word32)
import qualified Database.PostgreSQL.LibPQ as LibPQ
import Database.Persist (PersistValue (..), listToJSON, mapToJSON)
import Database.Persist.Types (LiteralType (..))
import qualified PostgreSQL.Binary.Encoding as PE

import Database.Persist.Postgresql.Internal.PgType

-- | Encode a 'PersistValue' to a libpq parameter triple.
--
-- Returns 'Nothing' for 'PersistNull'.
-- Returns 'Just (oid, bytes, format)' for non-null values.
--
-- 'PersistLiteral_ Unescaped' values should have been inlined into the SQL
-- text before calling this function. If encountered here, they are sent
-- as text-format parameters as a fallback.
encodePersistValue :: PersistValue -> Maybe (LibPQ.Oid, ByteString, LibPQ.Format)
encodePersistValue PersistNull = Nothing
encodePersistValue (PersistText t) =
    Just $ bin PgText (PE.text_strict t)
encodePersistValue (PersistByteString bs) =
    Just $ bin PgBytea (PE.bytea_strict bs)
encodePersistValue (PersistInt64 i)
    | i >= fromIntegral (minBound :: Int32) && i <= fromIntegral (maxBound :: Int32)
    = Just $ bin PgInt4 (PE.int4_int32 (fromIntegral i))
    | otherwise
    = Just $ bin PgInt8 (PE.int8_int64 i)
encodePersistValue (PersistDouble d) =
    Just $ bin PgFloat8 (PE.float8 d)
encodePersistValue (PersistRational r) =
    let (sci, _) = fromRationalRepetendUnlimited r
    in Just $ bin PgNumeric (PE.numeric sci)
encodePersistValue (PersistBool b) =
    Just $ bin PgBool (PE.bool b)
encodePersistValue (PersistDay d) =
    Just $ bin PgDate (PE.date d)
encodePersistValue (PersistTimeOfDay t) =
    Just $ bin PgTime (PE.time_int t)
encodePersistValue (PersistUTCTime t) =
    Just $ bin PgTimestamptz (PE.timestamptz_int t)
encodePersistValue (PersistList xs) =
    -- PersistList is used by persistent for embedded entities stored in varchar
    -- columns as JSON text. Send with OID 0 so PostgreSQL infers the type from
    -- column context, handling both text/varchar and jsonb columns correctly.
    -- PersistArray is used for native PostgreSQL arrays (e.g. from IN→ANY).
    let jsonText = listToJSON xs
    in Just (LibPQ.Oid 0, T.encodeUtf8 jsonText, LibPQ.Text)
encodePersistValue (PersistArray xs) = encodeAsArray xs
encodePersistValue (PersistMap m) =
    -- Send with OID 0 (unknown) in text format so PostgreSQL infers the type
    -- from column context. This handles both text/varchar columns (embedded
    -- entities as JSON text) and jsonb columns. Using oidText (25) would fail
    -- for jsonb columns since there is no implicit cast from text to jsonb.
    let jsonText = mapToJSON m
    in Just (LibPQ.Oid 0, T.encodeUtf8 jsonText, LibPQ.Text)
encodePersistValue (PersistLiteral_ DbSpecific s) =
    -- Send with OID 0 (unknown) in text format, letting PostgreSQL infer the
    -- type from context. This matches postgresql-simple's Unknown behavior and
    -- handles UUID, bytea, and other backend-specific types correctly.
    Just (LibPQ.Oid 0, s, LibPQ.Text)
encodePersistValue (PersistLiteral_ Escaped e) =
    -- Same as DbSpecific: send with OID 0 in text format for PostgreSQL to
    -- infer the type. Used for UUIDs and other opaque byte values.
    Just (LibPQ.Oid 0, e, LibPQ.Text)
encodePersistValue (PersistLiteral_ Unescaped l) =
    -- Unescaped literals are raw SQL fragments. They should normally be
    -- inlined into the SQL text by inlineUnescaped before reaching here.
    -- As a fallback, send as text format.
    Just (scalarOid PgText, l, LibPQ.Text)
encodePersistValue (PersistObjectId _) =
    error "Refusing to serialize a PersistObjectId to a PostgreSQL value"

-- | Construct a binary-format parameter triple from a scalar type and encoding.
bin :: PgScalar -> PE.Encoding -> (LibPQ.Oid, ByteString, LibPQ.Format)
bin s enc = (scalarOid s, PE.encodingBytes enc, LibPQ.Binary)

-- | Encode a list of 'PersistValue' as a native PostgreSQL array.
--
-- Infers the element type from the first non-null element. Falls back
-- to a text[] with text-encoded values for empty or heterogeneous lists.
encodeAsArray :: [PersistValue] -> Maybe (LibPQ.Oid, ByteString, LibPQ.Format)
encodeAsArray xs =
    case inferElementType xs of
        Just (elemOidW, arrOid, encElem) ->
            let encoding = PE.array_foldable elemOidW encElem xs
            in Just (arrOid, PE.encodingBytes encoding, LibPQ.Binary)
        Nothing ->
            -- Empty list or all nulls: send as empty text representation with
            -- OID 0 so PostgreSQL infers the array type from column context.
            -- Using a specific array OID (e.g. text[] 1009) would fail for
            -- non-text array columns like int8[], bool[], etc.
            Just (LibPQ.Oid 0, "{}", LibPQ.Text)

-- | Infer the PostgreSQL element type from the first non-null element
-- of a list. Returns (element OID as Word32, array OID, element encoder).
--
-- Returns 'Nothing' if the list is empty or contains only nulls.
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
