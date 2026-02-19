{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE UndecidableInstances #-}

-- | Composable binary codecs for PostgreSQL types.
--
-- 'PgDecode' and 'PgEncode' form the /value-level/ codec layer: they
-- operate on raw binary payloads ('PD.Value' \/ 'PE.Encoding') and
-- compose through PostgreSQL's compound-type wire formats (composites,
-- arrays, ranges).
--
-- The column-level layer ('FieldDecode' \/ 'FieldEncode') delegates
-- to these for compound types while handling OID dispatch itself.
--
-- Both layers receive an 'OidCache' so they can resolve
-- dynamically-assigned OIDs (composites, enums, domains).
module Database.Persist.Postgresql.Internal.PgCodec
    ( -- * Decode
      -- ** Reader types
      PgDecoder (..)
    , PgComposite (..)
      -- ** Class
    , PgDecode (..)
      -- ** Combinators
    , pgValue
    , pgComposite
    , pgField
    , pgFieldNullable
    , pgArray
    , pgArrayNullable

      -- * Encode
      -- ** Reader types
    , PgEncoder (..)
      -- ** Class
    , PgEncode (..)
      -- ** Combinators
    , pgConst
    , pgEncodeField
    , pgArrayEncoder
    ) where

import Control.Monad (replicateM)
import Data.ByteString (ByteString)
import Data.Int (Int16, Int32, Int64)
import Data.Proxy (Proxy (..))
import Data.Scientific (Scientific, fromRationalRepetendUnlimited)
import Data.Text (Text)
import Data.Time (Day, TimeOfDay, UTCTime)
import Data.Word (Word32)
import qualified PostgreSQL.Binary.Decoding as PD
import qualified PostgreSQL.Binary.Encoding as PE

import Database.Persist.Postgresql.Internal.PgType

---------------------------------------------------------------------------
-- Decode: reader types
---------------------------------------------------------------------------

-- | A value-level binary decoder parameterised by 'OidCache'.
--
-- Wraps @postgresql-binary@'s 'PD.Value' in a reader so the cache is
-- available to compound decoders (composites that want to validate
-- sub-field OIDs, etc.) without threading it manually.
newtype PgDecoder a = PgDecoder { runPgDecoder :: OidCache -> PD.Value a }

instance Functor PgDecoder where
    fmap f (PgDecoder g) = PgDecoder $ \c -> fmap f (g c)
    {-# INLINE fmap #-}

instance Applicative PgDecoder where
    pure a = PgDecoder $ \_ -> pure a
    {-# INLINE pure #-}
    PgDecoder f <*> PgDecoder a = PgDecoder $ \c -> f c <*> a c
    {-# INLINE (<*>) #-}

instance Monad PgDecoder where
    PgDecoder ma >>= k = PgDecoder $ \c -> do
        a <- ma c
        runPgDecoder (k a) c
    {-# INLINE (>>=) #-}

-- | A composite-field decoder parameterised by 'OidCache'.
--
-- Wraps @postgresql-binary@'s 'PD.Composite' applicative.  Build one
-- with 'pgField' \/ 'pgFieldNullable', then convert to a 'PgDecoder'
-- with 'pgComposite'.
newtype PgComposite a = PgComposite (OidCache -> PD.Composite a)

instance Functor PgComposite where
    fmap f (PgComposite g) = PgComposite $ \c -> fmap f (g c)
    {-# INLINE fmap #-}

instance Applicative PgComposite where
    pure a = PgComposite $ \_ -> pure a
    {-# INLINE pure #-}
    PgComposite f <*> PgComposite a = PgComposite $ \c -> f c <*> a c
    {-# INLINE (<*>) #-}

---------------------------------------------------------------------------
-- Decode: combinators
---------------------------------------------------------------------------

-- | Lift a raw @postgresql-binary@ decoder that doesn't need the cache.
pgValue :: PD.Value a -> PgDecoder a
pgValue v = PgDecoder $ \_ -> v
{-# INLINE pgValue #-}

-- | Build a 'PgDecoder' for a PostgreSQL composite type from its fields.
--
-- @
-- instance PgDecode Address where
--     pgDecoder = pgComposite $ Address
--         \<$\> pgField pgDecoder
--         \<*\> pgField pgDecoder
--         \<*\> pgField pgDecoder
-- @
pgComposite :: PgComposite a -> PgDecoder a
pgComposite (PgComposite f) = PgDecoder $ \c -> PD.composite (f c)
{-# INLINE pgComposite #-}

-- | Decode a non-nullable field inside a composite.
pgField :: PgDecoder a -> PgComposite a
pgField (PgDecoder f) = PgComposite $ \c ->
    PD.valueComposite (f c)
{-# INLINE pgField #-}

-- | Decode a nullable field inside a composite.
pgFieldNullable :: PgDecoder a -> PgComposite (Maybe a)
pgFieldNullable (PgDecoder f) = PgComposite $ \c ->
    PD.nullableValueComposite (f c)
{-# INLINE pgFieldNullable #-}

-- | Decode a one-dimensional PostgreSQL array of non-nullable elements.
pgArray :: PgDecoder a -> PgDecoder [a]
pgArray (PgDecoder f) = PgDecoder $ \c ->
    PD.array $ PD.dimensionArray replicateM (PD.valueArray (f c))
{-# INLINE pgArray #-}

-- | Decode a one-dimensional PostgreSQL array of nullable elements.
pgArrayNullable :: PgDecoder a -> PgDecoder [Maybe a]
pgArrayNullable (PgDecoder f) = PgDecoder $ \c ->
    PD.array $ PD.dimensionArray replicateM (PD.nullableValueArray (f c))
{-# INLINE pgArrayNullable #-}

---------------------------------------------------------------------------
-- Decode: class
---------------------------------------------------------------------------

-- | Value-level binary decoder for a Haskell type.
--
-- Scalar instances wrap the corresponding @postgresql-binary@ decoder.
-- Compound instances compose via 'pgComposite', 'pgField', 'pgArray'.
class PgDecode a where
    pgDecoder :: PgDecoder a

-- Scalars

instance PgDecode Bool where
    pgDecoder = pgValue PD.bool
    {-# INLINE pgDecoder #-}

instance PgDecode Int16 where
    pgDecoder = pgValue PD.int
    {-# INLINE pgDecoder #-}

instance PgDecode Int32 where
    pgDecoder = pgValue PD.int
    {-# INLINE pgDecoder #-}

instance PgDecode Int64 where
    pgDecoder = pgValue PD.int
    {-# INLINE pgDecoder #-}

instance PgDecode Int where
    pgDecoder = pgValue (fromIntegral <$> (PD.int :: PD.Value Int64))
    {-# INLINE pgDecoder #-}

instance PgDecode Double where
    pgDecoder = pgValue PD.float8
    {-# INLINE pgDecoder #-}

instance PgDecode Float where
    pgDecoder = pgValue PD.float4
    {-# INLINE pgDecoder #-}

instance PgDecode Scientific where
    pgDecoder = pgValue PD.numeric
    {-# INLINE pgDecoder #-}

instance PgDecode Rational where
    pgDecoder = pgValue (toRational <$> PD.numeric)
    {-# INLINE pgDecoder #-}

instance PgDecode Text where
    pgDecoder = pgValue PD.text_strict
    {-# INLINE pgDecoder #-}

instance PgDecode ByteString where
    pgDecoder = pgValue PD.bytea_strict
    {-# INLINE pgDecoder #-}

instance PgDecode Day where
    pgDecoder = pgValue PD.date
    {-# INLINE pgDecoder #-}

instance PgDecode TimeOfDay where
    pgDecoder = pgValue PD.time_int
    {-# INLINE pgDecoder #-}

instance PgDecode UTCTime where
    pgDecoder = pgValue PD.timestamptz_int
    {-# INLINE pgDecoder #-}

-- Compound

instance PgDecode a => PgDecode [a] where
    pgDecoder = pgArray pgDecoder
    {-# INLINE pgDecoder #-}

instance {-# OVERLAPPING #-} PgDecode a => PgDecode [Maybe a] where
    pgDecoder = pgArrayNullable pgDecoder
    {-# INLINE pgDecoder #-}

---------------------------------------------------------------------------
-- Encode: reader types
---------------------------------------------------------------------------

-- | A value-level binary encoder parameterised by 'OidCache'.
--
-- The cache is needed for composite and enum types whose OIDs are
-- assigned dynamically by PostgreSQL.
newtype PgEncoder a = PgEncoder { runPgEncoder :: OidCache -> a -> PE.Encoding }

instance Semigroup (PgEncoder a) where
    PgEncoder f <> PgEncoder g = PgEncoder $ \c a ->
        f c a <> g c a
    {-# INLINE (<>) #-}

-- | Lift a pure encoder that doesn't need the cache.
pgConst :: (a -> PE.Encoding) -> PgEncoder a
pgConst f = PgEncoder $ \_ -> f
{-# INLINE pgConst #-}

---------------------------------------------------------------------------
-- Encode: combinators
---------------------------------------------------------------------------

-- | Encode a value as a composite field (OID + payload).
pgEncodeField :: forall a. PgEncode a => OidCache -> a -> PE.Composite
pgEncodeField cache a =
    PE.field (pgTypeOid' cache (Proxy @a)) (runPgEncoder pgEncoder cache a)
{-# INLINE pgEncodeField #-}

-- | Build a 'PgEncoder' for a one-dimensional array of non-nullable elements.
pgArrayEncoder :: forall a. PgEncode a => PgEncoder [a]
pgArrayEncoder = PgEncoder $ \cache xs ->
    PE.array_foldable
        (pgTypeOid' cache (Proxy @a))
        (\x -> Just (runPgEncoder pgEncoder cache x))
        xs
{-# INLINE pgArrayEncoder #-}

-- | Build a 'PgEncoder' for a composite type from a function that
-- produces a 'PE.Composite' builder.
pgCompositeEncoder :: (OidCache -> a -> PE.Composite) -> PgEncoder a
pgCompositeEncoder f = PgEncoder $ \cache a -> PE.composite (f cache a)
{-# INLINE pgCompositeEncoder #-}

---------------------------------------------------------------------------
-- Encode: class
---------------------------------------------------------------------------

-- | Value-level binary encoder for a Haskell type.
--
-- 'pgEncoder' produces the binary payload. 'pgTypeOid'' returns the
-- PostgreSQL OID for the type, needed when this value appears as an
-- element inside a composite or array.
class PgEncode a where
    pgEncoder  :: PgEncoder a
    pgTypeOid' :: OidCache -> Proxy a -> Word32

-- Scalars

instance PgEncode Bool where
    pgEncoder = pgConst PE.bool
    pgTypeOid' _ _ = scalarOidWord32 PgBool
    {-# INLINE pgEncoder #-}

instance PgEncode Int16 where
    pgEncoder = pgConst PE.int2_int16
    pgTypeOid' _ _ = scalarOidWord32 PgInt2
    {-# INLINE pgEncoder #-}

instance PgEncode Int32 where
    pgEncoder = pgConst PE.int4_int32
    pgTypeOid' _ _ = scalarOidWord32 PgInt4
    {-# INLINE pgEncoder #-}

instance PgEncode Int64 where
    pgEncoder = pgConst PE.int8_int64
    pgTypeOid' _ _ = scalarOidWord32 PgInt8
    {-# INLINE pgEncoder #-}

instance PgEncode Int where
    pgEncoder = pgConst $ \i -> PE.int8_int64 (fromIntegral i)
    pgTypeOid' _ _ = scalarOidWord32 PgInt8
    {-# INLINE pgEncoder #-}

instance PgEncode Double where
    pgEncoder = pgConst PE.float8
    pgTypeOid' _ _ = scalarOidWord32 PgFloat8
    {-# INLINE pgEncoder #-}

instance PgEncode Float where
    pgEncoder = pgConst PE.float4
    pgTypeOid' _ _ = scalarOidWord32 PgFloat4
    {-# INLINE pgEncoder #-}

instance PgEncode Scientific where
    pgEncoder = pgConst PE.numeric
    pgTypeOid' _ _ = scalarOidWord32 PgNumeric
    {-# INLINE pgEncoder #-}

instance PgEncode Rational where
    pgEncoder = pgConst $ \r ->
        let (sci, _) = fromRationalRepetendUnlimited r
        in PE.numeric sci
    pgTypeOid' _ _ = scalarOidWord32 PgNumeric
    {-# INLINE pgEncoder #-}

instance PgEncode Text where
    pgEncoder = pgConst PE.text_strict
    pgTypeOid' _ _ = scalarOidWord32 PgText
    {-# INLINE pgEncoder #-}

instance PgEncode ByteString where
    pgEncoder = pgConst PE.bytea_strict
    pgTypeOid' _ _ = scalarOidWord32 PgBytea
    {-# INLINE pgEncoder #-}

instance PgEncode Day where
    pgEncoder = pgConst PE.date
    pgTypeOid' _ _ = scalarOidWord32 PgDate
    {-# INLINE pgEncoder #-}

instance PgEncode TimeOfDay where
    pgEncoder = pgConst PE.time_int
    pgTypeOid' _ _ = scalarOidWord32 PgTime
    {-# INLINE pgEncoder #-}

instance PgEncode UTCTime where
    pgEncoder = pgConst PE.timestamptz_int
    pgTypeOid' _ _ = scalarOidWord32 PgTimestamptz
    {-# INLINE pgEncoder #-}

-- Compound

instance PgEncode a => PgEncode [a] where
    pgEncoder = pgArrayEncoder
    pgTypeOid' cache _ = case arrayOidWord32 (pgTypeOid' cache (Proxy @a)) of
        Just oid -> oid
        Nothing  -> 0
    {-# INLINE pgEncoder #-}
