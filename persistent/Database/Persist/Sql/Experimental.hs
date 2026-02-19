{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE TypeFamilies #-}

-- | Drop-in replacement for "Database.Persist.Sql" that adds the
-- direct-decode\/encode path.
--
-- Re-exports everything from "Database.Persist.Sql" unchanged, plus:
--
-- * 'FromRow', 'RowReader', 'RowDecoder', 'FieldDecode', 'FieldRunner',
--   'prepareNextField' -- the decode-side core types.
-- * 'ToRow', 'ParamBuilder', 'FieldEncode', 'writeParam', 'buildParams',
--   'noParams' -- the encode-side core types.
-- * 'HasDirectQuery' -- for code that retains the concrete backend type.
-- * 'rawQueryDirect', 'rawSqlDirect', 'rawQueryDirectPV',
--   'rawSqlDirectPV' -- direct-path raw query functions.
-- * 'DirectEntity', 'rawSqlDirectCompat' -- for code that flows through
--   'SqlBackend' (the erased type).
--
-- Users switch by changing one import:
--
-- @
-- -- Before:
-- import Database.Persist.Sql
--
-- -- After (direct path, zero PersistValue on supported backends):
-- import Database.Persist.Sql.Experimental
-- @
--
-- All existing code continues to compile because the experimental
-- exports are strictly additive.  Functions from "Database.Persist.Sql"
-- are re-exported with identical signatures.
module Database.Persist.Sql.Experimental
    ( -- * Everything from "Database.Persist.Sql"
      module Database.Persist.Sql

      -- * Direct decode
    , RowReader (..)
    , RowDecoder (..)
    , FieldDecode (..)
    , FieldRunner (..)
    , FromRow (..)
    , DirectEntity (..)
    , nextField
    , prepareNextField
    , Counter
    , newCounter
    , runRowReader
    , runRowReaderCPS
    , runRowDecoderCPS

      -- * Direct encode
    , FieldEncode (..)
    , ParamBuilder (..)
    , ToRow (..)
    , writeParam
    , buildParams
    , noParams

      -- * Direct query execution (concrete backend)
    , HasDirectQuery (..)
    , rawQueryDirect
    , rawSqlDirect
    , rawQueryDirectPV
    , rawSqlDirectPV

      -- * Direct query execution (SqlBackend bridge)
    , rawSqlDirectCompat
    ) where

import Database.Persist.Sql

import Database.Persist.DirectDecode
    ( RowReader (..)
    , RowDecoder (..)
    , FieldDecode (..)
    , FieldRunner (..)
    , FromRow (..)
    , DirectEntity (..)
    , Counter
    , newCounter
    , nextField
    , prepareNextField
    , runRowReader
    , runRowReaderCPS
    , runRowDecoderCPS
    )

import Database.Persist.DirectEncode
    ( FieldEncode (..)
    , ParamBuilder (..)
    , ToRow (..)
    , writeParam
    , buildParams
    , noParams
    )

import Database.Persist.Sql.DirectRaw
    ( HasDirectQuery (..)
    , rawQueryDirect
    , rawSqlDirect
    , rawQueryDirectPV
    , rawSqlDirectPV
    , rawSqlDirectCompat
    )
