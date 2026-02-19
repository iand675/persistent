{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Shared internal utilities for the pipeline backend.
--
-- Contains escape functions, the 'PgInterval' type, and re-exports from the
-- migration module.
module Database.Persist.Postgresql.Internal
    ( PgInterval (..)
    , AlterDB (..)
    , AlterTable (..)
    , AlterColumn (..)
    , SafeToRemove
    , migrateStructured
    , migrateEntitiesStructured
    , mockMigrateStructured
    , addTable
    , findAlters
    , maySerial
    , mayDefault
    , showSqlType
    , showColumn
    , showAlter
    , showAlterDb
    , showAlterTable
    , getAddReference
    , udToPair
    , safeToRemove
    , postgresMkColumns
    , getAlters
    , escapeE
    , escapeF
    , escape
    ) where

import Data.Scientific (FPFormat (Fixed), formatScientific, fromRationalRepetendUnlimited)
import qualified Data.Text
import qualified Data.Text.Encoding
import Data.Time (NominalDiffTime)
import Database.Persist.Sql
import Database.Persist.Postgresql.Internal.Migration

-- | Represent Postgres interval using NominalDiffTime.
--
-- Note that this type cannot be losslessly round tripped through PostgreSQL.
-- For example the value @'PgInterval' 0.0000009@ will truncate extra
-- precision. And the value @'PgInterval' 9223372036854.775808@ will overflow.
newtype PgInterval = PgInterval {getPgInterval :: NominalDiffTime}
    deriving (Eq, Show)

instance PersistField PgInterval where
    toPersistValue (PgInterval ndt) =
        -- Inline the interval literal into the SQL text because binary-protocol
        -- numeric (PersistRational) can't be implicitly cast to interval, and
        -- text with OID 25 also can't. Unescaped literals get inlined before
        -- parameter encoding.
        let r = toRational ndt
            -- Format as a quoted interval literal: '123.456000 seconds'::interval
            -- Use Scientific for exact decimal representation (no Double precision loss)
            (sci, _) = fromRationalRepetendUnlimited r
            s = formatScientific Fixed Nothing sci
        in PersistLiteral_ Unescaped (Data.Text.Encoding.encodeUtf8
            (Data.Text.pack ("'" <> s <> " seconds'::interval")))
    fromPersistValue (PersistRational r) =
        Right $ PgInterval (fromRational r)
    fromPersistValue x =
        Left $ "PgInterval: expected PersistRational, got: " <> Data.Text.pack (show x)

instance PersistFieldSql PgInterval where
    sqlType _ = SqlOther "interval"
