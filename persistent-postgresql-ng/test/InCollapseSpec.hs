{-# LANGUAGE OverloadedStrings #-}

-- | Tests for the IN -> ANY SQL rewriting in the pipeline backend.
module InCollapseSpec (specs) where

import Test.Hspec
import Database.Persist (PersistValue (..))
import Database.Persist.Postgresql.Pipeline (inlineAndRewrite, collapseInClauses)

specs :: Spec
specs = describe "IN -> ANY collapsing" $ do
    describe "collapseInClauses" $ do
        it "collapses IN (?,?,?) into = ANY(?) with PersistArray" $ do
            let (sql, params) = collapseInClauses
                    "SELECT * FROM t WHERE \"id\" IN (?,?,?)"
                    [PersistInt64 1, PersistInt64 2, PersistInt64 3]
            sql `shouldBe` "SELECT * FROM t WHERE \"id\" = ANY(?)"
            params `shouldBe` [PersistArray [PersistInt64 1, PersistInt64 2, PersistInt64 3]]

        it "collapses NOT IN (?,?,?) into <> ALL(?) with PersistArray" $ do
            let (sql, params) = collapseInClauses
                    "SELECT * FROM t WHERE \"id\" NOT IN (?,?,?)"
                    [PersistInt64 1, PersistInt64 2, PersistInt64 3]
            sql `shouldBe` "SELECT * FROM t WHERE \"id\" <> ALL(?)"
            params `shouldBe` [PersistArray [PersistInt64 1, PersistInt64 2, PersistInt64 3]]

        it "does NOT collapse IN (?) with single param" $ do
            let (sql, params) = collapseInClauses
                    "SELECT * FROM t WHERE \"id\" IN (?)"
                    [PersistInt64 42]
            sql `shouldBe` "SELECT * FROM t WHERE \"id\" IN (?)"
            params `shouldBe` [PersistInt64 42]

        it "preserves params outside IN clauses" $ do
            let (sql, params) = collapseInClauses
                    "SELECT * FROM t WHERE \"name\" IN (?,?) AND \"age\" > ?"
                    [PersistText "a", PersistText "b", PersistInt64 21]
            sql `shouldBe` "SELECT * FROM t WHERE \"name\" = ANY(?) AND \"age\" > ?"
            params `shouldBe` [PersistArray [PersistText "a", PersistText "b"], PersistInt64 21]

        it "handles multiple IN clauses" $ do
            let (sql, params) = collapseInClauses
                    "WHERE \"a\" IN (?,?) AND \"b\" IN (?,?,?)"
                    [ PersistInt64 1, PersistInt64 2
                    , PersistText "x", PersistText "y", PersistText "z"
                    ]
            sql `shouldBe` "WHERE \"a\" = ANY(?) AND \"b\" = ANY(?)"
            params `shouldBe`
                [ PersistArray [PersistInt64 1, PersistInt64 2]
                , PersistArray [PersistText "x", PersistText "y", PersistText "z"]
                ]

        it "does not collapse ? inside string literals" $ do
            let (sql, params) = collapseInClauses
                    "SELECT * FROM t WHERE name = 'IN (?,?)' AND id IN (?,?)"
                    [PersistInt64 1, PersistInt64 2]
            sql `shouldBe` "SELECT * FROM t WHERE name = 'IN (?,?)' AND id = ANY(?)"
            params `shouldBe` [PersistArray [PersistInt64 1, PersistInt64 2]]

        it "passes through when no IN clauses" $ do
            let (sql, params) = collapseInClauses
                    "SELECT * FROM t WHERE id = ? AND name = ?"
                    [PersistInt64 1, PersistText "foo"]
            sql `shouldBe` "SELECT * FROM t WHERE id = ? AND name = ?"
            params `shouldBe` [PersistInt64 1, PersistText "foo"]

    describe "inlineAndRewrite (full pipeline)" $ do
        it "collapses IN and rewrites to $N" $ do
            let (sql, params) = inlineAndRewrite
                    "SELECT * FROM t WHERE \"id\" IN (?,?,?) AND \"name\" = ?"
                    [PersistInt64 1, PersistInt64 2, PersistInt64 3, PersistText "foo"]
            sql `shouldBe` "SELECT * FROM t WHERE \"id\" = ANY($1) AND \"name\" = $2"
            params `shouldBe`
                [ PersistArray [PersistInt64 1, PersistInt64 2, PersistInt64 3]
                , PersistText "foo"
                ]
