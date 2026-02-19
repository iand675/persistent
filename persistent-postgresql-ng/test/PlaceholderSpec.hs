{-# LANGUAGE OverloadedStrings #-}

module PlaceholderSpec (specs) where

import Test.Hspec
import Database.Persist.Postgresql.Internal.Placeholders (rewritePlaceholders)

specs :: Spec
specs = describe "rewritePlaceholders" $ do
    it "rewrites a single ? to $1" $ do
        rewritePlaceholders "SELECT * FROM t WHERE id = ?"
            `shouldBe` ("SELECT * FROM t WHERE id = $1", 1)

    it "rewrites multiple ? to $1, $2, ..." $ do
        rewritePlaceholders "INSERT INTO t (a, b, c) VALUES (?, ?, ?)"
            `shouldBe` ("INSERT INTO t (a, b, c) VALUES ($1, $2, $3)", 3)

    it "replaces ?? with literal ?" $ do
        rewritePlaceholders "RETURNING ??"
            `shouldBe` ("RETURNING ?", 0)

    it "handles mixed ? and ??" $ do
        rewritePlaceholders "INSERT INTO t (a) VALUES (?) RETURNING ??"
            `shouldBe` ("INSERT INTO t (a) VALUES ($1) RETURNING ?", 1)

    it "does not replace ? inside single-quoted strings" $ do
        rewritePlaceholders "SELECT * FROM t WHERE name = '?'"
            `shouldBe` ("SELECT * FROM t WHERE name = '?'", 0)

    it "handles escaped quotes in string literals" $ do
        rewritePlaceholders "SELECT * FROM t WHERE name = 'it''s a ?' AND id = ?"
            `shouldBe` ("SELECT * FROM t WHERE name = 'it''s a ?' AND id = $1", 1)

    it "does not replace ? inside double-quoted identifiers" $ do
        rewritePlaceholders "SELECT \"what?\" FROM t WHERE id = ?"
            `shouldBe` ("SELECT \"what?\" FROM t WHERE id = $1", 1)

    it "does not replace ? inside line comments" $ do
        rewritePlaceholders "SELECT * FROM t -- where id = ?\nWHERE name = ?"
            `shouldBe` ("SELECT * FROM t -- where id = ?\nWHERE name = $1", 1)

    it "does not replace ? inside block comments" $ do
        rewritePlaceholders "SELECT * FROM t /* where id = ? */ WHERE name = ?"
            `shouldBe` ("SELECT * FROM t /* where id = ? */ WHERE name = $1", 1)

    it "handles nested block comments" $ do
        rewritePlaceholders "SELECT /* outer /* inner ? */ still comment */ ?"
            `shouldBe` ("SELECT /* outer /* inner ? */ still comment */ $1", 1)

    it "handles empty input" $ do
        rewritePlaceholders "" `shouldBe` ("", 0)

    it "handles no placeholders" $ do
        rewritePlaceholders "SELECT 1" `shouldBe` ("SELECT 1", 0)

    it "handles large parameter counts" $ do
        let sql = mconcat $ replicate 100 "?,"
            (result, count) = rewritePlaceholders sql
        count `shouldBe` 100
