{-# LANGUAGE ViewPatterns #-}

-- | Unified PostgreSQL type\/OID classification.
--
-- Single source of truth for the mapping between PostgreSQL type OIDs and
-- the Haskell-side 'PgType' representation.  Both "Encoding" and "Decoding"
-- modules reference this module instead of maintaining their own OID tables.
--
-- 'fromOid' is designed for use as a view pattern:
--
-- @
-- f (fromOid -> Scalar PgBool)   = …
-- f (fromOid -> Array  PgInt8)   = …
-- f (fromOid -> Unrecognized _)  = …
-- @
module Database.Persist.Postgresql.Internal.PgType
    ( -- * Type classification
      PgScalar (..)
    , PgType (..)
      -- * OID → PgType  (view pattern)
    , fromOid
      -- * PgType → OID
    , pgTypeOid
    , scalarOid
    , scalarOidWord32
    , arrayOid
    , arrayOidWord32
      -- * OID cache for custom types
    , OidCache
    , emptyOidCache
    , resolveOid
    ) where

import Data.IntMap.Strict (IntMap)
import qualified Data.IntMap.Strict as IntMap
import Data.Text (Text)
import Data.Word (Word32)
import Foreign.C.Types (CUInt)
import qualified Database.PostgreSQL.LibPQ as LibPQ

-- | Known PostgreSQL scalar types.
data PgScalar
    = PgBool
    | PgBytea
    | PgChar
    | PgName
    | PgInt2
    | PgInt4
    | PgInt8
    | PgFloat4
    | PgFloat8
    | PgText
    | PgXml
    | PgMoney
    | PgBpchar
    | PgVarchar
    | PgDate
    | PgTime
    | PgTimestamp
    | PgTimestamptz
    | PgInterval
    | PgBit
    | PgVarbit
    | PgNumeric
    | PgVoid
    | PgJson
    | PgJsonb
    | PgUnknown
    -- ^ The PostgreSQL @unknown@ pseudotype (OID 705), used for untyped
    -- string literals.  Not to be confused with 'Unrecognized'.
    | PgUuid
    deriving (Eq, Ord, Show)

-- | Classified PostgreSQL type: a known scalar, a known array of a scalar,
-- a user-defined composite\/enum, or an OID we don't have a built-in
-- mapping for.
data PgType
    = Scalar !PgScalar
    | Array  !PgScalar
    | Composite !Text !Int
      -- ^ User-defined composite type.  Carries the type name and the
      -- array-type OID (0 if unknown), looked up from @pg_type@ at
      -- connection time.
    | CompositeArray !Text
      -- ^ Array of a user-defined composite.  Carries the element type name.
    | Enum !Text !Int
      -- ^ User-defined enum.  Carries the type name and the array-type OID.
    | EnumArray !Text
      -- ^ Array of a user-defined enum.  Carries the element type name.
    | Unrecognized !Int
    deriving (Eq, Show)

---------------------------------------------------------------------------
-- OID → PgType
---------------------------------------------------------------------------

-- | Classify a @libpq@ 'LibPQ.Oid' into a 'PgType'.
--
-- Intended for use as a view pattern so that callers can pattern-match on
-- structured types rather than raw integers.
fromOid :: LibPQ.Oid -> PgType
fromOid (LibPQ.Oid n) = fromCUInt n

fromCUInt :: CUInt -> PgType
fromCUInt 16   = Scalar PgBool
fromCUInt 17   = Scalar PgBytea
fromCUInt 18   = Scalar PgChar
fromCUInt 19   = Scalar PgName
fromCUInt 20   = Scalar PgInt8
fromCUInt 21   = Scalar PgInt2
fromCUInt 23   = Scalar PgInt4
fromCUInt 25   = Scalar PgText
fromCUInt 114  = Scalar PgJson
fromCUInt 142  = Scalar PgXml
fromCUInt 700  = Scalar PgFloat4
fromCUInt 701  = Scalar PgFloat8
fromCUInt 705  = Scalar PgUnknown
fromCUInt 790  = Scalar PgMoney
fromCUInt 1042 = Scalar PgBpchar
fromCUInt 1043 = Scalar PgVarchar
fromCUInt 1082 = Scalar PgDate
fromCUInt 1083 = Scalar PgTime
fromCUInt 1114 = Scalar PgTimestamp
fromCUInt 1184 = Scalar PgTimestamptz
fromCUInt 1186 = Scalar PgInterval
fromCUInt 1560 = Scalar PgBit
fromCUInt 1562 = Scalar PgVarbit
fromCUInt 1700 = Scalar PgNumeric
fromCUInt 2278 = Scalar PgVoid
fromCUInt 2950 = Scalar PgUuid
fromCUInt 3802 = Scalar PgJsonb
-- Arrays
fromCUInt 143  = Array PgXml
fromCUInt 199  = Array PgJson
fromCUInt 791  = Array PgMoney
fromCUInt 1000 = Array PgBool
fromCUInt 1001 = Array PgBytea
fromCUInt 1002 = Array PgChar
fromCUInt 1003 = Array PgName
fromCUInt 1005 = Array PgInt2
fromCUInt 1007 = Array PgInt4
fromCUInt 1009 = Array PgText
fromCUInt 1014 = Array PgBpchar
fromCUInt 1015 = Array PgVarchar
fromCUInt 1016 = Array PgInt8
fromCUInt 1021 = Array PgFloat4
fromCUInt 1022 = Array PgFloat8
fromCUInt 1115 = Array PgTimestamp
fromCUInt 1182 = Array PgDate
fromCUInt 1183 = Array PgTime
fromCUInt 1185 = Array PgTimestamptz
fromCUInt 1187 = Array PgInterval
fromCUInt 1231 = Array PgNumeric
fromCUInt 1561 = Array PgBit
fromCUInt 1563 = Array PgVarbit
fromCUInt 2951 = Array PgUuid
fromCUInt 3807 = Array PgJsonb
fromCUInt n    = Unrecognized (fromIntegral n)

---------------------------------------------------------------------------
-- PgType → OID
---------------------------------------------------------------------------

-- | The OID for a 'PgType'.
pgTypeOid :: PgType -> LibPQ.Oid
pgTypeOid (Scalar s)          = scalarOid s
pgTypeOid (Array s)           = maybe (LibPQ.Oid 0) id (arrayOid s)
pgTypeOid (Composite _ _)     = LibPQ.Oid 0
pgTypeOid (CompositeArray _)  = LibPQ.Oid 0
pgTypeOid (Enum _ _)          = LibPQ.Oid 0
pgTypeOid (EnumArray _)       = LibPQ.Oid 0
pgTypeOid (Unrecognized n)    = LibPQ.Oid (fromIntegral n)

-- | The scalar OID.
scalarOid :: PgScalar -> LibPQ.Oid
scalarOid = LibPQ.Oid . scalarCUInt

-- | The scalar OID as 'Word32', for @postgresql-binary@ array element
-- encoding which takes the element OID as a 'Word32'.
scalarOidWord32 :: PgScalar -> Word32
scalarOidWord32 = fromIntegral . scalarCUInt

scalarCUInt :: PgScalar -> CUInt
scalarCUInt PgBool        = 16
scalarCUInt PgBytea       = 17
scalarCUInt PgChar        = 18
scalarCUInt PgName        = 19
scalarCUInt PgInt2        = 21
scalarCUInt PgInt4        = 23
scalarCUInt PgInt8        = 20
scalarCUInt PgFloat4      = 700
scalarCUInt PgFloat8      = 701
scalarCUInt PgText        = 25
scalarCUInt PgXml         = 142
scalarCUInt PgMoney       = 790
scalarCUInt PgBpchar      = 1042
scalarCUInt PgVarchar     = 1043
scalarCUInt PgDate        = 1082
scalarCUInt PgTime        = 1083
scalarCUInt PgTimestamp   = 1114
scalarCUInt PgTimestamptz = 1184
scalarCUInt PgInterval    = 1186
scalarCUInt PgBit         = 1560
scalarCUInt PgVarbit      = 1562
scalarCUInt PgNumeric     = 1700
scalarCUInt PgVoid        = 2278
scalarCUInt PgJson        = 114
scalarCUInt PgJsonb       = 3802
scalarCUInt PgUnknown     = 705
scalarCUInt PgUuid        = 2950

-- | The array OID corresponding to a scalar type, if one exists.
arrayOid :: PgScalar -> Maybe LibPQ.Oid
arrayOid = fmap LibPQ.Oid . arrayCUInt

arrayCUInt :: PgScalar -> Maybe CUInt
arrayCUInt PgBool        = Just 1000
arrayCUInt PgBytea       = Just 1001
arrayCUInt PgChar        = Just 1002
arrayCUInt PgName        = Just 1003
arrayCUInt PgInt2        = Just 1005
arrayCUInt PgInt4        = Just 1007
arrayCUInt PgInt8        = Just 1016
arrayCUInt PgFloat4      = Just 1021
arrayCUInt PgFloat8      = Just 1022
arrayCUInt PgText        = Just 1009
arrayCUInt PgXml         = Just 143
arrayCUInt PgMoney       = Just 791
arrayCUInt PgBpchar      = Just 1014
arrayCUInt PgVarchar     = Just 1015
arrayCUInt PgDate        = Just 1182
arrayCUInt PgTime        = Just 1183
arrayCUInt PgTimestamp   = Just 1115
arrayCUInt PgTimestamptz = Just 1185
arrayCUInt PgInterval    = Just 1187
arrayCUInt PgBit         = Just 1561
arrayCUInt PgVarbit      = Just 1563
arrayCUInt PgNumeric     = Just 1231
arrayCUInt PgJson        = Just 199
arrayCUInt PgJsonb       = Just 3807
arrayCUInt PgUuid        = Just 2951
arrayCUInt PgVoid        = Nothing
arrayCUInt PgUnknown     = Nothing

-- | Reverse lookup: given a scalar element OID (as 'Word32'), return
-- the corresponding array OID.  Used by 'PgEncode' instances for
-- @[a]@ to tag the encoded array parameter.
arrayOidWord32 :: Word32 -> Maybe Word32
arrayOidWord32 w = case fromCUInt (fromIntegral w) of
    Scalar s -> fromIntegral . (\(LibPQ.Oid o) -> o) <$> arrayOid s
    _        -> Nothing

---------------------------------------------------------------------------
-- OID cache
---------------------------------------------------------------------------

-- | Cache for dynamically-discovered type OIDs (custom enums, composites,
-- domains, etc.) that aren't in the built-in table.  Keyed by raw OID
-- integer.
--
-- Currently unused by the decoding path, but wired into 'PgConn' so that
-- future custom-type support can populate and consult it without changing
-- any signatures.
type OidCache = IntMap PgType

emptyOidCache :: OidCache
emptyOidCache = IntMap.empty

-- | Classify an OID, falling back to the cache for OIDs not in the
-- built-in table.
resolveOid :: OidCache -> LibPQ.Oid -> PgType
resolveOid cache oid = case fromOid oid of
    Unrecognized n -> maybe (Unrecognized n) id (IntMap.lookup n cache)
    known          -> known
