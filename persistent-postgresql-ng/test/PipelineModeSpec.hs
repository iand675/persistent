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

module PipelineModeSpec (specs, specsWith) where

import Control.Monad.Trans.Resource (runResourceT)
import Database.Persist.Postgresql.Pipeline (withPipeline)
import PgPipelineInit

share
    [mkPersist sqlSettings, mkMigrate "pipelineMigrate"]
    [persistLowerCase|
PipelineItem
    name Text
    value Int
    deriving Show Eq
|]

db :: SqlPersistT (LoggingT (ResourceT IO)) a -> IO a
db = dbWith FetchAll

dbWith :: FetchMode -> SqlPersistT (LoggingT (ResourceT IO)) a -> IO a
dbWith mode actions = runResourceT $ runConnWith_ mode $ do
    void $ runMigrationSilent pipelineMigrate
    actions

specs :: Spec
specs = specsWith FetchAll

specsWith :: FetchMode -> Spec
specsWith mode = describe "Pipeline mode (automatic)" $ do
    let db' = dbWith mode

    it "multiple deletes are pipelined" $ db' $ do
        deleteWhere ([] :: [Filter PipelineItem])
        keys <- mapM insert
            [ PipelineItem "a" 1
            , PipelineItem "b" 2
            , PipelineItem "c" 3
            ]
        forM_ keys delete
        remaining <- selectList ([] :: [Filter PipelineItem]) []
        liftIO $ remaining @?= []

    it "multiple updates are pipelined" $ db' $ do
        deleteWhere ([] :: [Filter PipelineItem])
        keys <- mapM insert
            [ PipelineItem "x" 10
            , PipelineItem "y" 20
            , PipelineItem "z" 30
            ]
        forM_ keys $ \k -> update k [PipelineItemValue =. 99]
        items <- selectList ([] :: [Filter PipelineItem]) []
        let vals = map (pipelineItemValue . entityVal) items
        liftIO $ vals @?= [99, 99, 99]

    it "mixed DML then read sees prior writes" $ db' $ do
        deleteWhere ([] :: [Filter PipelineItem])
        k1 <- insert $ PipelineItem "first" 1
        update k1 [PipelineItemValue =. 42]
        items <- selectList ([] :: [Filter PipelineItem]) []
        liftIO $ length items @?= 1
        liftIO $ (pipelineItemValue . entityVal . head) items @?= 42

    it "deleteWhere is pipelined" $ db' $ do
        deleteWhere ([] :: [Filter PipelineItem])
        _ <- insert $ PipelineItem "del1" 1
        _ <- insert $ PipelineItem "del2" 2
        deleteWhere [PipelineItemValue ==. 1]
        remaining <- selectList ([] :: [Filter PipelineItem]) []
        liftIO $ length remaining @?= 1
        liftIO $ (pipelineItemName . entityVal . head) remaining @?= "del2"

    it "connection works across multiple transactions" $ db' $ do
        deleteWhere ([] :: [Filter PipelineItem])
        _ <- insert $ PipelineItem "txn1" 100
        items1 <- selectList ([] :: [Filter PipelineItem]) []
        liftIO $ length items1 @?= 1

    it "empty transaction succeeds" $ db' $ do
        return ()

    it "replace is pipelined" $ db' $ do
        deleteWhere ([] :: [Filter PipelineItem])
        k <- insert $ PipelineItem "orig" 1
        replace k (PipelineItem "replaced" 2)
        mitem <- get k
        liftIO $ mitem @?= Just (PipelineItem "replaced" 2)

    it "withPipeline is a no-op (pipeline always on)" $ db' $ do
        deleteWhere ([] :: [Filter PipelineItem])
        withPipeline $ do
            _ <- insert $ PipelineItem "inside" 42
            items <- selectList ([] :: [Filter PipelineItem]) []
            liftIO $ length items @?= 1
