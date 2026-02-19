{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE StandaloneDeriving #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE TypeOperators #-}
{-# LANGUAGE UndecidableInstances #-}

-- | Regression tests for Hedis-style automatic pipelining.
--
-- These tests verify that all pipelined operations produce correct
-- results when interleaved in various patterns:
--
-- * Back-to-back reads (get, getBy, count, exists)
-- * Back-to-back inserts with RETURNING
-- * Writes followed by reads
-- * Reads followed by writes followed by reads
-- * Mixed operations across entity types
-- * Large batches (100+ operations)
module PipelineRegressionSpec (specs) where

import Control.Monad.Trans.Resource (runResourceT)
import qualified Data.Map.Strict as Map
import Data.Maybe (catMaybes, isJust, isNothing)
import qualified Data.Text as T
import PgPipelineInit

share
    [mkPersist sqlSettings, mkMigrate "pipeRegMigrate"]
    [persistLowerCase|
PipeReg
    name Text
    value Int
    UniquePipeRegName name
    deriving Show Eq

PipeRegOther
    label Text
    score Double
    deriving Show Eq
|]

dbWith :: FetchMode -> SqlPersistT (LoggingT (ResourceT IO)) a -> IO a
dbWith mode actions = runResourceT $ runConnWith_ mode $ do
    void $ runMigrationSilent pipeRegMigrate
    deleteWhere ([] :: [Filter PipeReg])
    deleteWhere ([] :: [Filter PipeRegOther])
    actions

specs :: Spec
specs = describe "Pipeline regression" $ do
    forM_ [("FetchAll", FetchAll), ("FetchSingleRow", FetchSingleRow)] $
        \(modeName, mode) -> describe modeName $ do
            let db = dbWith mode

            ---------------------------------------------------------------------------
            -- Back-to-back gets (Hedis-style pipelining)
            ---------------------------------------------------------------------------

            describe "back-to-back get" $ do
                it "returns correct results for 10 keys" $ db $ do
                    keys <- mapM insert
                        [ PipeReg (T.pack $ "g" <> show i) (i * 10) | i <- [1..10 :: Int] ]
                    results <- mapM get keys
                    liftIO $ length (catMaybes results) @?= 10
                    liftIO $ forM_ (zip [1..] results) $ \(i :: Int, mr) ->
                        mr @?= Just (PipeReg (T.pack $ "g" <> show i) (i * 10))

                it "returns Nothing for missing keys" $ db $ do
                    k <- insert $ PipeReg "exists" 1
                    let missingK = toSqlKey 999999
                    results <- sequence [get k, get missingK, get k]
                    liftIO $ map isJust results @?= [True, False, True]

                it "handles 100 gets" $ db $ do
                    keys <- mapM insert
                        [ PipeReg (T.pack $ "h" <> show i) i | i <- [1..100 :: Int] ]
                    results <- mapM get keys
                    liftIO $ length (catMaybes results) @?= 100

            ---------------------------------------------------------------------------
            -- Back-to-back inserts (pipelined RETURNING)
            ---------------------------------------------------------------------------

            describe "back-to-back insert" $ do
                it "returns distinct keys for 10 inserts" $ db $ do
                    keys <- mapM insert
                        [ PipeReg (T.pack $ "ins" <> show i) i | i <- [1..10 :: Int] ]
                    liftIO $ length keys @?= 10
                    liftIO $ length (Map.fromList (zip keys keys)) @?= 10

                it "inserted records are readable" $ db $ do
                    keys <- mapM insert
                        [ PipeReg (T.pack $ "ir" <> show i) (i * 100) | i <- [1..5 :: Int] ]
                    results <- mapM get keys
                    liftIO $ forM_ (zip [1..] results) $ \(i :: Int, mr) ->
                        mr @?= Just (PipeReg (T.pack $ "ir" <> show i) (i * 100))

            ---------------------------------------------------------------------------
            -- Back-to-back getBy (unique lookups)
            ---------------------------------------------------------------------------

            describe "back-to-back getBy" $ do
                it "finds existing records" $ db $ do
                    mapM_ insert
                        [ PipeReg "alice" 1, PipeReg "bob" 2, PipeReg "carol" 3 ]
                    results <- mapM (getBy . UniquePipeRegName)
                        ["alice", "bob", "carol"]
                    liftIO $ length (catMaybes results) @?= 3
                    liftIO $ map (fmap (pipeRegValue . entityVal)) results
                        @?= [Just 1, Just 2, Just 3]

                it "returns Nothing for missing" $ db $ do
                    _ <- insert $ PipeReg "present" 1
                    results <- sequence
                        [ getBy (UniquePipeRegName "present")
                        , getBy (UniquePipeRegName "absent")
                        ]
                    liftIO $ isJust (head results) @?= True
                    liftIO $ isNothing (results !! 1) @?= True

            ---------------------------------------------------------------------------
            -- Back-to-back count / exists
            ---------------------------------------------------------------------------

            describe "back-to-back count and exists" $ do
                it "counts correctly" $ db $ do
                    mapM_ insert [ PipeReg (T.pack $ "c" <> show i) i | i <- [1..5 :: Int] ]
                    counts <- sequence
                        [ count ([] :: [Filter PipeReg])
                        , count [PipeRegValue >. 3]
                        , count [PipeRegValue <. 0]
                        ]
                    liftIO $ counts @?= [5, 2, 0]

                it "exists correctly" $ db $ do
                    mapM_ insert [ PipeReg "e1" 1, PipeReg "e2" 2 ]
                    results <- sequence
                        [ exists ([] :: [Filter PipeReg])
                        , exists [PipeRegValue ==. 1]
                        , exists [PipeRegValue ==. 999]
                        ]
                    liftIO $ results @?= [True, True, False]

            ---------------------------------------------------------------------------
            -- Interleaved writes and reads
            ---------------------------------------------------------------------------

            describe "interleaved writes and reads" $ do
                it "write-read-write-read" $ db $ do
                    k1 <- insert $ PipeReg "wr1" 10
                    r1 <- get k1
                    k2 <- insert $ PipeReg "wr2" 20
                    r2 <- get k2
                    liftIO $ r1 @?= Just (PipeReg "wr1" 10)
                    liftIO $ r2 @?= Just (PipeReg "wr2" 20)

                it "fire-and-forget writes then reads see results" $ db $ do
                    k1 <- insert $ PipeReg "ff1" 1
                    k2 <- insert $ PipeReg "ff2" 2
                    k3 <- insert $ PipeReg "ff3" 3
                    update k1 [PipeRegValue =. 100]
                    update k2 [PipeRegValue =. 200]
                    delete k3
                    r1 <- get k1
                    r2 <- get k2
                    r3 <- get k3
                    liftIO $ r1 @?= Just (PipeReg "ff1" 100)
                    liftIO $ r2 @?= Just (PipeReg "ff2" 200)
                    liftIO $ r3 @?= Nothing

                it "replace then get" $ db $ do
                    k <- insert $ PipeReg "rep" 1
                    replace k (PipeReg "rep" 999)
                    r <- get k
                    liftIO $ r @?= Just (PipeReg "rep" 999)

                it "deleteWhere then count" $ db $ do
                    mapM_ insert [ PipeReg (T.pack $ "dw" <> show i) i | i <- [1..10 :: Int] ]
                    deleteWhere [PipeRegValue <=. 5]
                    n <- count ([] :: [Filter PipeReg])
                    liftIO $ n @?= 5

                it "updateWhere then selectList" $ db $ do
                    mapM_ insert [ PipeReg (T.pack $ "uw" <> show i) i | i <- [1..5 :: Int] ]
                    updateWhere [PipeRegValue <=. 3] [PipeRegValue =. 0]
                    items <- selectList ([] :: [Filter PipeReg]) [Asc PipeRegValue]
                    let vals = map (pipeRegValue . entityVal) items
                    liftIO $ filter (== 0) vals @?= [0, 0, 0]
                    liftIO $ length vals @?= 5

            ---------------------------------------------------------------------------
            -- Cross-entity operations
            ---------------------------------------------------------------------------

            describe "cross-entity operations" $ do
                it "interleave inserts across tables" $ db $ do
                    k1 <- insert $ PipeReg "cross1" 1
                    k2 <- insert $ PipeRegOther "other1" 1.5
                    k3 <- insert $ PipeReg "cross2" 2
                    k4 <- insert $ PipeRegOther "other2" 2.5
                    r1 <- get k1
                    r2 <- get k2
                    r3 <- get k3
                    r4 <- get k4
                    liftIO $ r1 @?= Just (PipeReg "cross1" 1)
                    liftIO $ r2 @?= Just (PipeRegOther "other1" 1.5)
                    liftIO $ r3 @?= Just (PipeReg "cross2" 2)
                    liftIO $ r4 @?= Just (PipeRegOther "other2" 2.5)

            ---------------------------------------------------------------------------
            -- Large batches
            ---------------------------------------------------------------------------

            describe "large batches" $ do
                it "100 inserts then 100 gets" $ db $ do
                    keys <- mapM insert
                        [ PipeReg (T.pack $ "batch" <> show i) i | i <- [1..100 :: Int] ]
                    results <- mapM get keys
                    liftIO $ length (catMaybes results) @?= 100

                it "100 deletes then count" $ db $ do
                    keys <- mapM insert
                        [ PipeReg (T.pack $ "del" <> show i) i | i <- [1..100 :: Int] ]
                    forM_ keys delete
                    n <- count ([] :: [Filter PipeReg])
                    liftIO $ n @?= 0

                it "100 updates then verify" $ db $ do
                    keys <- mapM insert
                        [ PipeReg (T.pack $ "upd" <> show i) i | i <- [1..100 :: Int] ]
                    forM_ keys $ \k -> update k [PipeRegValue =. 42]
                    results <- mapM get keys
                    liftIO $ all (== Just 42) (map (fmap pipeRegValue) results) @?= True

            ---------------------------------------------------------------------------
            -- Edge cases
            ---------------------------------------------------------------------------

            describe "edge cases" $ do
                it "empty transaction" $ db $ return ()

                it "get nonexistent key" $ db $ do
                    r <- get (toSqlKey 999999 :: Key PipeReg)
                    liftIO $ r @?= Nothing

                it "count empty table" $ db $ do
                    n <- count ([] :: [Filter PipeReg])
                    liftIO $ n @?= 0

                it "exists empty table" $ db $ do
                    b <- exists ([] :: [Filter PipeReg])
                    liftIO $ b @?= False

                it "getBy nonexistent unique" $ db $ do
                    r <- getBy (UniquePipeRegName "nonexistent")
                    liftIO $ r @?= Nothing

                it "insert then immediate get same transaction" $ db $ do
                    k <- insert $ PipeReg "immediate" 42
                    r <- get k
                    liftIO $ r @?= Just (PipeReg "immediate" 42)

                it "upsert pipeline" $ db $ do
                    e1 <- upsert (PipeReg "upserted" 1) [PipeRegValue =. 1]
                    e2 <- upsert (PipeReg "upserted" 2) [PipeRegValue =. 2]
                    r <- getBy (UniquePipeRegName "upserted")
                    liftIO $ pipeRegValue (entityVal e1) @?= 1
                    liftIO $ pipeRegValue (entityVal e2) @?= 2
                    liftIO $ (pipeRegValue . entityVal) <$> r @?= Just 2
