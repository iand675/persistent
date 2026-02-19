{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Rewrite @?@ placeholders to PostgreSQL @$1, $2, ...@ numbered parameters.
--
-- This replaces the functionality that @postgresql-simple@ provides internally.
-- We must be careful to:
--
-- * Replace @?@ with @$N@
-- * Replace @??@ with a literal @?@ (used by persistent for column expansion, e.g. @RETURNING ??@)
-- * Skip contents of string literals (@\'...\'@), identifiers (@\"...\"@),
--   and comments (@--@ line comments, @/* ... */@ block comments)
module Database.Persist.Postgresql.Internal.Placeholders
    ( rewritePlaceholders
      -- * Numbered parameter detection
    , ParamStyle (..)
    , detectParamStyle
      -- * SQL lexer helpers (shared with Pipeline.hs)
    , skipStringLiteral
    , skipQuotedIdent
    , skipBlockComment
    ) where

import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Builder as BB
import qualified Data.ByteString.Lazy as LBS
import Data.Char (isDigit, ord)
import Data.Word (Word8)


-- | Rewrite @?@-style placeholders to @$1, $2, ...@ numbered parameters.
--
-- Returns the rewritten SQL and the total number of parameters found.
--
-- @??@ is replaced with a literal @?@ (not a parameter).
rewritePlaceholders :: ByteString -> (ByteString, Int)
rewritePlaceholders input =
    let (builder, count) = go input 0 mempty
    in (LBS.toStrict (BB.toLazyByteString builder), count)
  where
    go :: ByteString -> Int -> BB.Builder -> (BB.Builder, Int)
    go bs !n !acc
        | BS.null bs = (acc, n)
        | otherwise =
            let c = BS.head bs
                rest = BS.tail bs
            in case c of
                -- String literal: copy through including contents
                39 {- '\'' -} ->
                    let (literal, after) = skipStringLiteral rest
                    in go after n (acc <> BB.word8 39 <> BB.byteString literal)

                -- Quoted identifier: copy through including contents
                34 {- '"' -} ->
                    let (ident, after) = skipQuotedIdent rest
                    in go after n (acc <> BB.word8 34 <> BB.byteString ident)

                -- Line comment: copy through to end of line
                45 {- '-' -}
                    | not (BS.null rest) && BS.head rest == 45 ->
                        let (comment, after) = BS.break (== 10) rest
                        in go after n (acc <> BB.word8 45 <> BB.byteString comment)

                -- Block comment: copy through to closing */
                47 {- '/' -}
                    | not (BS.null rest) && BS.head rest == 42 {- '*' -} ->
                        let (comment, after) = skipBlockComment (BS.tail rest) 1
                        in go after n (acc <> BB.byteString "/*" <> BB.byteString comment)

                -- Placeholder
                63 {- '?' -}
                    -- ?? -> literal ?
                    | not (BS.null rest) && BS.head rest == 63 ->
                        go (BS.tail rest) n (acc <> BB.word8 63)
                    -- ? -> $N
                    | otherwise ->
                        let n' = n + 1
                        in go rest n' (acc <> BB.word8 36 <> BB.intDec n')

                -- Anything else: copy through
                _ -> go rest n (acc <> BB.word8 c)

-- SQL lexer helpers. These use index-based scanning for efficiency
-- (no intermediate ByteString allocations per character), only doing
-- a single splitAt at the boundary.

-- | Skip a string literal (everything after the opening @\'@).
-- Returns (consumed bytes including closing @\'@, remaining input).
-- Handles @\'\'@ escape sequences.
skipStringLiteral :: ByteString -> (ByteString, ByteString)
skipStringLiteral = goStr 0
  where
    goStr !i bs
        | i >= BS.length bs = (bs, BS.empty)
        | BS.index bs i == 39 {- '\'' -} =
            if i + 1 < BS.length bs && BS.index bs (i + 1) == 39
                then goStr (i + 2) bs
                else BS.splitAt (i + 1) bs
        | otherwise = goStr (i + 1) bs

-- | Skip a quoted identifier (everything after the opening @\"@).
-- Returns (consumed bytes including closing @\"@, remaining input).
-- Handles @\"\"@ escape sequences.
skipQuotedIdent :: ByteString -> (ByteString, ByteString)
skipQuotedIdent = goId 0
  where
    goId !i bs
        | i >= BS.length bs = (bs, BS.empty)
        | BS.index bs i == 34 {- '"' -} =
            if i + 1 < BS.length bs && BS.index bs (i + 1) == 34
                then goId (i + 2) bs
                else BS.splitAt (i + 1) bs
        | otherwise = goId (i + 1) bs

-- | Skip a block comment (after the opening delimiter).
-- Handles nested block comments. Returns (consumed bytes including
-- the closing delimiter, remaining input).
skipBlockComment :: ByteString -> Int -> (ByteString, ByteString)
skipBlockComment = goBlk 0
  where
    goBlk !i bs !depth
        | i >= BS.length bs = (bs, BS.empty)
        | i + 1 < BS.length bs
        , BS.index bs i == 42 {- '*' -}, BS.index bs (i + 1) == 47 {- '/' -} =
            if depth <= 1
                then BS.splitAt (i + 2) bs
                else goBlk (i + 2) bs (depth - 1)
        | i + 1 < BS.length bs
        , BS.index bs i == 47 {- '/' -}, BS.index bs (i + 1) == 42 {- '*' -} =
            goBlk (i + 2) bs (depth + 1)
        | otherwise = goBlk (i + 1) bs depth

---------------------------------------------------------------------------
-- Numbered parameter detection
---------------------------------------------------------------------------

-- | Parameter placeholder style detected in a SQL statement.
data ParamStyle
    = QuestionMarkParams
    -- ^ Traditional @?@ placeholders (persistent style). Each @?@ is a
    -- distinct positional parameter.
    | NumberedParams !Int
    -- ^ PostgreSQL-native @$N@ placeholders.  The 'Int' is the highest
    -- @$N@ found. A single @$1@ can appear multiple times in the query,
    -- referencing the same parameter value.
    deriving (Eq, Show)

-- | Scan a SQL statement (skipping string literals, quoted identifiers,
-- and comments) for @$N@ patterns.  If any are found, return
-- 'NumberedParams' with the max N; otherwise 'QuestionMarkParams'.
detectParamStyle :: ByteString -> ParamStyle
detectParamStyle = go 0
  where
    go :: Int -> ByteString -> ParamStyle
    go !maxN bs
        | BS.null bs = if maxN > 0 then NumberedParams maxN else QuestionMarkParams
        | otherwise =
            let c = BS.head bs
                rest = BS.tail bs
            in case c of
                39 {- '\'' -} ->
                    let (_lit, after) = skipStringLiteral rest
                    in go maxN after
                34 {- '"' -} ->
                    let (_ident, after) = skipQuotedIdent rest
                    in go maxN after
                45 {- '-' -}
                    | not (BS.null rest) && BS.head rest == 45 ->
                        let (_comment, after) = BS.break (== 10) rest
                        in go maxN after
                47 {- '/' -}
                    | not (BS.null rest) && BS.head rest == 42 ->
                        let (_comment, after) = skipBlockComment (BS.tail rest) 1
                        in go maxN after
                36 {- '$' -} ->
                    let (digits, after) = BS.span (\w -> isDigit (chr w)) rest
                    in if BS.null digits
                        then go maxN after
                        else
                            let n = BS.foldl' (\acc w -> acc * 10 + (ord (chr w) - 48)) 0 digits
                            in go (max maxN n) after
                _ -> go maxN rest

    chr :: Word8 -> Char
    chr = toEnum . fromIntegral
