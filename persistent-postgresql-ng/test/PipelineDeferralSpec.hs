{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE StandaloneDeriving #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE TypeOperators #-}
{-# LANGUAGE UndecidableInstances #-}

-- | Tests proving that pipeline mode defers result evaluation.
--
-- Reads the @pgPending@ counter directly to verify that fire-and-forget
-- operations (delete, update, replace, etc.) increment the counter without
-- reading results, and that drain points (get, selectList, commit) reset it.
module PipelineDeferralSpec (specs) where

import Control.Exception (SomeException, try)
import Control.Monad.Trans.Resource (runResourceT)
import Data.IORef (readIORef)
import Database.Persist.Postgresql.Pipeline (getPipelineConn)
import Database.Persist.Postgresql.Pipeline.Internal (PgConn (..))
import PgPipelineInit

share
    [mkPersist sqlSettings, mkMigrate "deferralMigrate"]
    [persistLowerCase|
DeferItem
    name Text
    value Int
    deriving Show Eq
|]

db :: SqlPersistT (LoggingT (ResourceT IO)) a -> IO a
db actions = runResourceT $ runConn_ $ do
    void $ runMigrationSilent deferralMigrate
    actions

-- | Read the pending result count from the pipeline.
getPending :: (MonadIO m) => SqlPersistT m Int
getPending = do
    backend <- ask
    case getPipelineConn backend of
        Nothing -> error "getPending: no PgConn (not a pipeline backend)"
        Just pc -> liftIO $ length <$> readIORef (pgPending pc)

specs :: Spec
specs = describe "Pipeline deferral (pgPending counter)" $ do

    it "delete increments pgPending, get drains it" $ db $ do
        deleteWhere ([] :: [Filter DeferItem])
        k1 <- insert $ DeferItem "a" 1
        k2 <- insert $ DeferItem "b" 2
        k3 <- insert $ DeferItem "c" 3

        -- insert uses stmtQuery (RETURNING), so pending should be 0
        n0 <- getPending
        liftIO $ n0 `shouldBe` 0

        -- delete uses stmtExecute (fire-and-forget)
        delete k1
        n1 <- getPending
        liftIO $ n1 `shouldBe` 1

        delete k2
        n2 <- getPending
        liftIO $ n2 `shouldBe` 2

        -- get uses stmtQuery → drains all pending first
        _ <- get k3
        n3 <- getPending
        liftIO $ n3 `shouldBe` 0

    it "update increments pgPending, selectList drains it" $ db $ do
        deleteWhere ([] :: [Filter DeferItem])
        k1 <- insert $ DeferItem "x" 10
        k2 <- insert $ DeferItem "y" 20

        n0 <- getPending
        liftIO $ n0 `shouldBe` 0

        update k1 [DeferItemValue =. 99]
        n1 <- getPending
        liftIO $ n1 `shouldBe` 1

        update k2 [DeferItemValue =. 99]
        n2 <- getPending
        liftIO $ n2 `shouldBe` 2

        -- selectList drains pending
        items <- selectList ([] :: [Filter DeferItem]) []
        n3 <- getPending
        liftIO $ n3 `shouldBe` 0
        liftIO $ map (deferItemValue . entityVal) items `shouldBe` [99, 99]

    it "replace increments pgPending" $ db $ do
        deleteWhere ([] :: [Filter DeferItem])
        k <- insert $ DeferItem "orig" 1

        n0 <- getPending
        liftIO $ n0 `shouldBe` 0

        replace k (DeferItem "replaced" 2)
        n1 <- getPending
        liftIO $ n1 `shouldBe` 1

        mitem <- get k
        n2 <- getPending
        liftIO $ n2 `shouldBe` 0
        liftIO $ mitem `shouldBe` Just (DeferItem "replaced" 2)

    it "deleteWhere increments pgPending" $ db $ do
        deleteWhere ([] :: [Filter DeferItem])
        _ <- insert $ DeferItem "del1" 1
        _ <- insert $ DeferItem "del2" 2

        n0 <- getPending
        liftIO $ n0 `shouldBe` 0

        deleteWhere [DeferItemValue ==. 1]
        n1 <- getPending
        liftIO $ n1 `shouldBe` 1

        remaining <- selectList ([] :: [Filter DeferItem]) []
        n2 <- getPending
        liftIO $ n2 `shouldBe` 0
        liftIO $ length remaining `shouldBe` 1

    it "updateWhere increments pgPending" $ db $ do
        deleteWhere ([] :: [Filter DeferItem])
        _ <- insert $ DeferItem "uw1" 1
        _ <- insert $ DeferItem "uw2" 2

        n0 <- getPending
        liftIO $ n0 `shouldBe` 0

        updateWhere [DeferItemValue ==. 1] [DeferItemValue =. 100]
        n1 <- getPending
        liftIO $ n1 `shouldBe` 1

        updateWhere [DeferItemValue ==. 2] [DeferItemValue =. 200]
        n2 <- getPending
        liftIO $ n2 `shouldBe` 2

        items <- selectList ([] :: [Filter DeferItem]) [Asc DeferItemValue]
        n3 <- getPending
        liftIO $ n3 `shouldBe` 0
        liftIO $ map (deferItemValue . entityVal) items `shouldBe` [100, 200]

    it "many fire-and-forget operations accumulate" $ db $ do
        deleteWhere ([] :: [Filter DeferItem])
        keys <- mapM insert
            [ DeferItem "m1" 1, DeferItem "m2" 2, DeferItem "m3" 3
            , DeferItem "m4" 4, DeferItem "m5" 5, DeferItem "m6" 6
            , DeferItem "m7" 7, DeferItem "m8" 8, DeferItem "m9" 9
            , DeferItem "m10" 10
            ]

        -- 10 deletes, all fire-and-forget
        forM_ keys delete
        n <- getPending
        liftIO $ n `shouldBe` 10

        -- selectList drains all 10 at once
        remaining <- selectList ([] :: [Filter DeferItem]) []
        nAfter <- getPending
        liftIO $ nAfter `shouldBe` 0
        liftIO $ remaining `shouldBe` []

    it "first select forces only prior DML, second batch stays pending" $ db $ do
        -- Proves that drain is scoped: only DML before the read is forced.
        -- DML after the read remains pending until the next drain point.
        deleteWhere ([] :: [Filter DeferItem])
        k1 <- insert $ DeferItem "a" 1
        k2 <- insert $ DeferItem "b" 2

        -- Batch 1: two updates (fire-and-forget)
        update k1 [DeferItemValue =. 10]
        update k2 [DeferItemValue =. 20]
        n1 <- getPending
        liftIO $ n1 `shouldBe` 2

        -- First select: drains batch 1
        items1 <- selectList ([] :: [Filter DeferItem]) [Asc DeferItemName]
        n2 <- getPending
        liftIO $ n2 `shouldBe` 0
        liftIO $ map (deferItemValue . entityVal) items1 `shouldBe` [10, 20]

        -- Batch 2: two more updates (new pending, independent of batch 1)
        update k1 [DeferItemValue =. 100]
        update k2 [DeferItemValue =. 200]
        n3 <- getPending
        liftIO $ n3 `shouldBe` 2  -- batch 2 is pending, NOT forced by first select

        -- Second select: drains batch 2
        items2 <- selectList ([] :: [Filter DeferItem]) [Asc DeferItemName]
        n4 <- getPending
        liftIO $ n4 `shouldBe` 0
        liftIO $ map (deferItemValue . entityVal) items2 `shouldBe` [100, 200]

    it "without a second read, second batch remains pending" $ db $ do
        -- Proves that DML results are ONLY forced by explicit drain points.
        -- If you never read after the second batch, those results stay pending
        -- (commit at transaction end will eventually drain them).
        deleteWhere ([] :: [Filter DeferItem])
        k <- insert $ DeferItem "x" 1

        -- First DML + read
        update k [DeferItemValue =. 10]
        n1 <- getPending
        liftIO $ n1 `shouldBe` 1

        Just item1 <- get k
        n2 <- getPending
        liftIO $ n2 `shouldBe` 0
        liftIO $ deferItemValue item1 `shouldBe` 10

        -- Second DML — NOT forced by the prior get
        update k [DeferItemValue =. 20]
        n3 <- getPending
        liftIO $ n3 `shouldBe` 1  -- still pending, first read didn't force this

        -- Third DML — also not forced
        update k [DeferItemValue =. 30]
        n4 <- getPending
        liftIO $ n4 `shouldBe` 2  -- both second and third are pending

        -- Only when we read again does the second batch drain
        Just item2 <- get k
        n5 <- getPending
        liftIO $ n5 `shouldBe` 0  -- both forced now
        liftIO $ deferItemValue item2 `shouldBe` 30

    it "interleaved read-write: each read only forces prior writes" $ db $ do
        -- Step-by-step interleaving to prove each read forces exactly
        -- the writes that preceded it, and no more.
        deleteWhere ([] :: [Filter DeferItem])
        k <- insert $ DeferItem "z" 0

        -- Write 1
        update k [DeferItemValue =. 1]
        liftIO . (1 `shouldBe`) =<< getPending

        -- Read 1: forces write 1
        Just v1 <- get k
        liftIO . (0 `shouldBe`) =<< getPending
        liftIO $ deferItemValue v1 `shouldBe` 1

        -- Write 2
        update k [DeferItemValue =. 2]
        liftIO . (1 `shouldBe`) =<< getPending

        -- Write 3 (stacks on write 2)
        update k [DeferItemValue =. 3]
        liftIO . (2 `shouldBe`) =<< getPending

        -- Read 2: forces writes 2 and 3 together
        Just v2 <- get k
        liftIO . (0 `shouldBe`) =<< getPending
        liftIO $ deferItemValue v2 `shouldBe` 3

        -- Write 4
        update k [DeferItemValue =. 4]
        liftIO . (1 `shouldBe`) =<< getPending

        -- Read 3: forces write 4
        Just v3 <- get k
        liftIO . (0 `shouldBe`) =<< getPending
        liftIO $ deferItemValue v3 `shouldBe` 4

    it "commit drains all pending (no explicit read needed)" $ db $ do
        -- This test uses transactionSave (which commits the current
        -- transaction and begins a new one) to prove that commit is
        -- a drain point even without any read operations.
        deleteWhere ([] :: [Filter DeferItem])
        k1 <- insert $ DeferItem "c1" 1
        k2 <- insert $ DeferItem "c2" 2

        delete k1
        delete k2
        n <- getPending
        liftIO $ n `shouldBe` 2

        -- transactionSave commits + begins a new transaction
        transactionSave

        -- After commit, pending should be 0
        -- (the new BEGIN from transactionSave is also fire-and-forget,
        -- but it gets drained by the next read operation)
        nAfterCommit <- getPending
        -- BEGIN from the new transaction is pending
        liftIO $ nAfterCommit `shouldBe` 1

        -- Verify the deletes actually took effect
        remaining <- selectList ([] :: [Filter DeferItem]) []
        liftIO $ remaining `shouldBe` []

    it "insert (RETURNING) is a drain point" $ db $ do
        -- insert uses stmtQuery for the RETURNING clause, so it must
        -- drain all pending DML before executing.
        deleteWhere ([] :: [Filter DeferItem])
        k1 <- insert $ DeferItem "drain1" 1

        -- Fire-and-forget DML
        update k1 [DeferItemValue =. 99]
        n1 <- getPending
        liftIO $ n1 `shouldBe` 1

        -- insert triggers drain (stmtQuery for RETURNING)
        _ <- insert $ DeferItem "drain2" 2
        n2 <- getPending
        liftIO $ n2 `shouldBe` 0

        -- Verify the update was applied (it was drained by the insert)
        Just item <- get k1
        liftIO $ deferItemValue item `shouldBe` 99

    it "rawExecute is fire-and-forget" $ db $ do
        deleteWhere ([] :: [Filter DeferItem])
        _ <- insert $ DeferItem "raw" 1

        n0 <- getPending
        liftIO $ n0 `shouldBe` 0

        -- rawExecute uses stmtExecute → fire-and-forget
        rawExecute "UPDATE \"defer_item\" SET \"value\" = 42" []
        n1 <- getPending
        liftIO $ n1 `shouldBe` 1

        rawExecute "UPDATE \"defer_item\" SET \"value\" = 99" []
        n2 <- getPending
        liftIO $ n2 `shouldBe` 2

        -- Read forces drain
        items <- selectList ([] :: [Filter DeferItem]) []
        n3 <- getPending
        liftIO $ n3 `shouldBe` 0
        liftIO $ map (deferItemValue . entityVal) items `shouldBe` [99]

    it "count is a drain point" $ db $ do
        deleteWhere ([] :: [Filter DeferItem])
        _ <- insert $ DeferItem "cnt1" 1
        _ <- insert $ DeferItem "cnt2" 2

        -- Fire-and-forget
        deleteWhere [DeferItemValue ==. 1]
        n1 <- getPending
        liftIO $ n1 `shouldBe` 1

        -- count uses stmtQuery → drains pending
        c <- count ([] :: [Filter DeferItem])
        n2 <- getPending
        liftIO $ n2 `shouldBe` 0
        liftIO $ c `shouldBe` 1

    it "exists is a drain point" $ db $ do
        deleteWhere ([] :: [Filter DeferItem])
        k <- insert $ DeferItem "ex" 1

        delete k
        n1 <- getPending
        liftIO $ n1 `shouldBe` 1

        -- exists uses stmtQuery → drains pending
        e <- exists [DeferItemName ==. "ex"]
        n2 <- getPending
        liftIO $ n2 `shouldBe` 0
        liftIO $ e `shouldBe` False

    it "error in deferred DML surfaces at next drain point" $ do
        -- A fire-and-forget query that will fail (bad table name).
        -- The error is deferred until the next drain point (selectList).
        result <- (try $ db $ do
            deleteWhere ([] :: [Filter DeferItem])
            _ <- insert $ DeferItem "err" 1
            -- Fire-and-forget an invalid query
            rawExecute "UPDATE \"nonexistent_table\" SET x = 1" []
            n <- getPending
            liftIO $ n `shouldBe` 1
            -- selectList triggers drain → error surfaces
            _ <- selectList ([] :: [Filter DeferItem]) []
            return ()
            ) :: IO (Either SomeException ())
        case result of
            Left _e -> return ()  -- error propagated correctly
            Right () -> expectationFailure "Expected exception from deferred bad query"

    it "connection pool works after deferred error + rollback" $ do
        -- After the above error, verify the pool gives us a working
        -- connection. (runSqlPool called connRollback, cleaning up
        -- the pipeline before returning the connection to the pool.)
        _ <- try $ db $ do
            rawExecute "UPDATE \"nonexistent_table\" SET x = 1" []
            _ <- selectList ([] :: [Filter DeferItem]) []
            return ()
          :: IO (Either SomeException ())
        -- Fresh transaction should work fine
        db $ do
            deleteWhere ([] :: [Filter DeferItem])
            k <- insert $ DeferItem "recovery" 42
            Just item <- get k
            liftIO $ deferItemValue item `shouldBe` 42
