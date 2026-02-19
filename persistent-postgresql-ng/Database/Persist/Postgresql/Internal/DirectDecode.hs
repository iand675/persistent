{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE UndecidableInstances #-}

-- | Direct field decoding for PostgreSQL.
--
-- 'prepareField' inspects the column OID once (classifying it into a
-- 'PgType'), then returns a 'FieldRunner' closure that calls the
-- appropriate @postgresql-binary@ decoder on each row without
-- re-dispatching on the OID.
module Database.Persist.Postgresql.Internal.DirectDecode
    ( PgRowEnv (..)
    , compositeFieldDecode
    ) where

import Data.ByteString (ByteString)
import Data.Int (Int16, Int32, Int64)
import Data.Scientific (Scientific)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Time (Day, TimeOfDay, UTCTime, localTimeToUTC, utc)
import qualified Data.Vector as V
import qualified Database.PostgreSQL.LibPQ as LibPQ
import qualified PostgreSQL.Binary.Decoding as PD

import Database.Persist.DirectDecode (FieldDecode (..), FieldRunner (..))
import Database.Persist.Names (FieldNameDB (..))
import Database.Persist.Postgresql.Internal.PgCodec (PgDecode (..), runPgDecoder)
import Database.Persist.Postgresql.Internal.PgType

-- | Row environment for PostgreSQL direct decoding.
data PgRowEnv = PgRowEnv
    { pgResult   :: !LibPQ.Result
    , pgRow      :: !LibPQ.Row
    , pgCols     :: !(V.Vector (LibPQ.Column, PgType))
    , pgRowCache :: !OidCache
    }

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

{-# INLINE decodeWith #-}
decodeWith :: PD.Value a -> ByteString -> (Text -> IO r) -> (a -> IO r) -> IO r
decodeWith decoder bs onErr onOk =
    case PD.valueParser decoder bs of
        Left err -> onErr err
        Right v  -> onOk v

{-# INLINE readBytes #-}
readBytes :: PgRowEnv -> Int -> (Text -> IO r) -> (ByteString -> IO r) -> IO r
readBytes env col onErr onOk = do
    let (c, _) = pgCols env V.! col
    mbs <- LibPQ.getvalue' (pgResult env) (pgRow env) c
    case mbs of
        Nothing -> onErr "unexpected NULL"
        Just bs -> onOk bs

{-# INLINE mismatch #-}
mismatch :: PgType -> Text -> (Text -> IO r) -> IO r
mismatch pt expected onErr =
    onErr ("cannot decode " <> T.pack (show pt) <> " as " <> expected)

-- | Build a FieldRunner that reads bytes from the row and decodes them.
{-# INLINE mkRunner #-}
mkRunner :: Int -> PD.Value a -> FieldRunner PgRowEnv a
mkRunner col decoder = FieldRunner $ \env onErr onOk ->
    readBytes env col onErr $ \bs -> decodeWith decoder bs onErr onOk

-- | Build a FieldRunner that reads bytes and applies a post-decode conversion.
{-# INLINE mkRunnerWith #-}
mkRunnerWith :: Int -> PD.Value a -> (a -> b) -> FieldRunner PgRowEnv b
mkRunnerWith col decoder f = FieldRunner $ \env onErr onOk ->
    readBytes env col onErr $ \bs -> decodeWith decoder bs onErr (onOk . f)

---------------------------------------------------------------------------
-- FieldDecode instances: prepareField inspects OID once, returns FieldRunner
---------------------------------------------------------------------------

instance FieldDecode PgRowEnv Bool where
    prepareField env _ col onErr onOk =
        let (_, pt) = pgCols env V.! col
        in case pt of
            Scalar PgBool -> onOk (mkRunner col PD.bool)
            _             -> mismatch pt "Bool" onErr

instance FieldDecode PgRowEnv Int16 where
    prepareField env _ col onErr onOk =
        let (_, pt) = pgCols env V.! col
        in case pt of
            Scalar PgInt2 -> onOk (mkRunner col (PD.int :: PD.Value Int16))
            _             -> mismatch pt "Int16" onErr

instance FieldDecode PgRowEnv Int32 where
    prepareField env _ col onErr onOk =
        let (_, pt) = pgCols env V.! col
        in case pt of
            Scalar PgInt4 -> onOk (mkRunner col (PD.int :: PD.Value Int32))
            Scalar PgInt2 -> onOk (mkRunnerWith col (PD.int :: PD.Value Int16) fromIntegral)
            _             -> mismatch pt "Int32" onErr

instance FieldDecode PgRowEnv Int64 where
    prepareField env _ col onErr onOk =
        let (_, pt) = pgCols env V.! col
        in case pt of
            Scalar PgInt8 -> onOk (mkRunner col (PD.int :: PD.Value Int64))
            Scalar PgInt4 -> onOk (mkRunnerWith col (PD.int :: PD.Value Int32) fromIntegral)
            Scalar PgInt2 -> onOk (mkRunnerWith col (PD.int :: PD.Value Int16) fromIntegral)
            _             -> mismatch pt "Int64" onErr

instance FieldDecode PgRowEnv Int where
    prepareField env _ col onErr onOk =
        let (_, pt) = pgCols env V.! col
        in case pt of
            Scalar PgInt8 -> onOk (mkRunnerWith col (PD.int :: PD.Value Int64) fromIntegral)
            Scalar PgInt4 -> onOk (mkRunnerWith col (PD.int :: PD.Value Int32) fromIntegral)
            Scalar PgInt2 -> onOk (mkRunnerWith col (PD.int :: PD.Value Int16) fromIntegral)
            _             -> mismatch pt "Int" onErr

instance FieldDecode PgRowEnv Double where
    prepareField env _ col onErr onOk =
        let (_, pt) = pgCols env V.! col
        in case pt of
            Scalar PgFloat8 -> onOk (mkRunner col PD.float8)
            Scalar PgFloat4 -> onOk (mkRunnerWith col PD.float4 realToFrac)
            _               -> mismatch pt "Double" onErr

instance FieldDecode PgRowEnv Scientific where
    prepareField env _ col onErr onOk =
        let (_, pt) = pgCols env V.! col
        in case pt of
            Scalar PgNumeric -> onOk (mkRunner col PD.numeric)
            _                -> mismatch pt "Scientific" onErr

instance FieldDecode PgRowEnv Rational where
    prepareField env _ col onErr onOk =
        let (_, pt) = pgCols env V.! col
        in case pt of
            Scalar PgNumeric -> onOk (mkRunnerWith col PD.numeric (toRational :: Scientific -> Rational))
            Scalar PgMoney   -> onOk (mkRunnerWith col (PD.int :: PD.Value Int64) fromIntegral)
            _                -> mismatch pt "Rational" onErr

instance FieldDecode PgRowEnv Text where
    prepareField env _ col onErr onOk =
        let (_, pt) = pgCols env V.! col
        in case pt of
            Scalar PgText    -> onOk (mkRunner col PD.text_strict)
            Scalar PgVarchar -> onOk (mkRunner col PD.text_strict)
            Scalar PgBpchar  -> onOk (mkRunner col PD.text_strict)
            Scalar PgChar    -> onOk (mkRunner col PD.text_strict)
            Scalar PgName    -> onOk (mkRunner col PD.text_strict)
            _                -> mismatch pt "Text" onErr

instance FieldDecode PgRowEnv ByteString where
    prepareField env _ col onErr onOk =
        let (_, pt) = pgCols env V.! col
        in case pt of
            Scalar PgBytea   -> onOk (mkRunner col PD.bytea_strict)
            Scalar PgXml     -> onOk (mkRunner col PD.bytea_strict)
            Scalar PgJson    -> onOk (mkRunner col PD.bytea_strict)
            Scalar PgJsonb   -> onOk (mkRunner col (PD.jsonb_bytes Right))
            Scalar PgBit     -> onOk (mkRunner col PD.bytea_strict)
            Scalar PgVarbit  -> onOk (mkRunner col PD.bytea_strict)
            Scalar PgUnknown -> onOk (mkRunner col PD.bytea_strict)
            _                -> mismatch pt "ByteString" onErr

instance FieldDecode PgRowEnv Day where
    prepareField env _ col onErr onOk =
        let (_, pt) = pgCols env V.! col
        in case pt of
            Scalar PgDate -> onOk (mkRunner col PD.date)
            _             -> mismatch pt "Day" onErr

instance FieldDecode PgRowEnv TimeOfDay where
    prepareField env _ col onErr onOk =
        let (_, pt) = pgCols env V.! col
        in case pt of
            Scalar PgTime -> onOk (mkRunner col PD.time_int)
            _             -> mismatch pt "TimeOfDay" onErr

instance FieldDecode PgRowEnv UTCTime where
    prepareField env _ col onErr onOk =
        let (_, pt) = pgCols env V.! col
        in case pt of
            Scalar PgTimestamptz -> onOk (mkRunner col PD.timestamptz_int)
            Scalar PgTimestamp   -> onOk (mkRunnerWith col PD.timestamp_int (localTimeToUTC utc))
            _                    -> mismatch pt "UTCTime" onErr

---------------------------------------------------------------------------
-- Maybe wrapper: NULL -> Nothing, otherwise delegate
---------------------------------------------------------------------------

instance FieldDecode PgRowEnv a => FieldDecode PgRowEnv (Maybe a) where
    prepareField env name col onErr onOk =
        prepareField @PgRowEnv @a env name col onErr $ \inner ->
            onOk $ FieldRunner $ \env' onErr' onOk' -> do
                let (c, _) = pgCols env' V.! col
                mbs <- LibPQ.getvalue' (pgResult env') (pgRow env') c
                case mbs of
                    Nothing -> onOk' Nothing
                    Just _  -> runField inner env' onErr' (onOk' . Just)

---------------------------------------------------------------------------
-- Generic array instance via PgDecode
---------------------------------------------------------------------------

instance {-# OVERLAPPABLE #-} PgDecode a => FieldDecode PgRowEnv [a] where
    prepareField env _ col onErr onOk =
        let (_, pt) = pgCols env V.! col
            cache = pgRowCache env
            decoder = runPgDecoder (pgDecoder @[a]) cache
        in case pt of
            Array _        -> onOk (mkRunner col decoder)
            Unrecognized _ -> onOk (mkRunner col decoder)
            _              -> mismatch pt "array" onErr

instance {-# OVERLAPPING #-} PgDecode a => FieldDecode PgRowEnv [Maybe a] where
    prepareField env _ col onErr onOk =
        let (_, pt) = pgCols env V.! col
            cache = pgRowCache env
            decoder = runPgDecoder (pgDecoder @[Maybe a]) cache
        in case pt of
            Array _        -> onOk (mkRunner col decoder)
            Unrecognized _ -> onOk (mkRunner col decoder)
            _              -> mismatch pt "array" onErr

---------------------------------------------------------------------------
-- Composite helper
---------------------------------------------------------------------------

-- | Build a 'FieldDecode' for a PostgreSQL composite type from its
-- 'PgDecode' instance.  Accepts any 'Unrecognized' OID (composites
-- have dynamically-assigned OIDs) or a resolved 'Composite' name.
--
-- @
-- instance FieldDecode PgRowEnv Address where
--     prepareField = compositeFieldDecode
-- @
compositeFieldDecode
    :: PgDecode a
    => PgRowEnv -> FieldNameDB -> Int
    -> (Text -> IO r) -> (FieldRunner PgRowEnv a -> IO r) -> IO r
compositeFieldDecode env _ col onErr onOk =
    let (_, pt) = pgCols env V.! col
        cache = pgRowCache env
        decoder = runPgDecoder pgDecoder cache
    in case pt of
        Composite _ _  -> onOk (mkRunner col decoder)
        Unrecognized _ -> onOk (mkRunner col decoder)
        _              -> mismatch pt "composite" onErr
