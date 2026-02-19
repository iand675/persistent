{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DerivingStrategies #-}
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

-- | Benchmarks comparing persistent-postgresql-ng (binary protocol)
-- against persistent-postgresql (text protocol via postgresql-simple).
--
-- Run with:
--
-- @
-- stack bench persistent-postgresql-ng
-- @
--
-- Requires PostgreSQL running on localhost:5432 with a @test@ database
-- accessible by the current user (or the @postgres@ role).
module Main (main) where

import Control.Exception (evaluate)
import Control.Monad (forM_, void)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Logger (runNoLoggingT)
import Criterion.Main
import qualified Data.ByteString.Char8 as B8
import Data.Int (Int64)
import Data.Maybe (fromMaybe)
import Data.Pool (Pool)
import Data.Text (Text)
import qualified Data.Text as T
import Control.Monad.Trans.Reader (ReaderT, withReaderT)
import Database.Persist
import Database.Persist.Class.PersistStore (BackendCompatible (..))
import Database.Persist.Sql
import Database.Persist.TH
import System.Environment (lookupEnv)

import qualified Database.Persist.Postgresql as PgSimple
import qualified Database.Persist.Postgresql.Pipeline as PgPipeline

share
    [mkPersist sqlSettings, mkMigrate "benchMigrate"]
    [persistLowerCase|
BenchPerson
    name Text
    age Int
    email Text
    UniqueBenchPersonEmail email
    deriving Show Eq
|]

getConnString :: IO B8.ByteString
getConnString = do
    host <- fromMaybe "localhost" <$> lookupEnv "PGHOST"
    port <- fromMaybe "5432" <$> lookupEnv "PGPORT"
    user <- fromMaybe "postgres" <$> lookupEnv "PGUSER"
    db   <- fromMaybe "test" <$> lookupEnv "PGDATABASE"
    pure $ B8.pack $ "host=" <> host <> " port=" <> port
        <> " user=" <> user <> " dbname=" <> db

cleanTablesPl :: ReaderT (PgPipeline.WriteBackend PgPipeline.PostgreSQLBackend) IO ()
cleanTablesPl = deleteWhere ([] :: [Filter BenchPerson])

cleanTablesSim :: SqlPersistT IO ()
cleanTablesSim = deleteWhere ([] :: [Filter BenchPerson])

people :: Int -> [BenchPerson]
people n =
    [ BenchPerson
        (T.pack $ "Person " <> show i)
        (20 + i `mod` 60)
        (T.pack $ "person" <> show i <> "@test.com")
    | i <- [1..n]
    ]

pl :: Pool (PgPipeline.WriteBackend PgPipeline.PostgreSQLBackend)
   -> ReaderT (PgPipeline.WriteBackend PgPipeline.PostgreSQLBackend) IO a -> IO a
pl pool action = runSqlPool action pool


sim :: Pool SqlBackend -> SqlPersistT IO a -> IO a
sim pool action = runSqlPool action pool

main :: IO ()
main = do
    connStr <- getConnString

    pipelinePool <- runNoLoggingT $ PgPipeline.createPostgresqlPipelinePool
        PgPipeline.defaultPipelineSettings
            { PgPipeline.pipelineConnStr  = connStr
            , PgPipeline.pipelinePoolSize = 1
            }
    simplePool <- runNoLoggingT $ PgSimple.createPostgresqlPool connStr 1

    pl pipelinePool $ withReaderT projectBackend $ void $ runMigrationSilent benchMigrate

    let p  = pl pipelinePool
        s  = sim simplePool

    defaultMain
        [ bgroup "delete x100 then select (pipeline sweet spot)"
            [ bench "pipeline" $ whnfIO $ p $ do
                cleanTablesPl
                keys <- mapM insert (people 100)
                forM_ keys delete
                void $ selectList ([] :: [Filter BenchPerson]) []
            , bench "simple"   $ whnfIO $ s $ do
                cleanTablesSim
                keys <- mapM insert (people 100)
                mapM_ delete keys
                void $ selectList ([] :: [Filter BenchPerson]) []
            ]

        , bgroup "update x100 then select (pipeline sweet spot)"
            [ bench "pipeline" $ whnfIO $ p $ do
                cleanTablesPl
                keys <- mapM insert (people 100)
                forM_ keys $ \k -> update k [BenchPersonAge =. 99]
                void $ selectList ([] :: [Filter BenchPerson]) []
            , bench "simple"   $ whnfIO $ s $ do
                cleanTablesSim
                keys <- mapM insert (people 100)
                forM_ keys $ \k -> update k [BenchPersonAge =. 99]
                void $ selectList ([] :: [Filter BenchPerson]) []
            ]

        , bgroup "mixed DML x100 (delete+update+replace, no reads until end)"
            [ bench "pipeline" $ whnfIO $ p $ do
                cleanTablesPl
                keys <- mapM insert (people 300)
                let (delKeys, rest) = splitAt 100 keys
                let (updKeys, repKeys) = splitAt 100 rest
                forM_ delKeys delete
                forM_ updKeys $ \k -> update k [BenchPersonAge =. 99]
                forM_ (zip repKeys (people 100)) $ \(k, person) ->
                    replace k (person { benchPersonAge = 42 })
                void $ selectList ([] :: [Filter BenchPerson]) []
            , bench "simple"   $ whnfIO $ s $ do
                cleanTablesSim
                keys <- mapM insert (people 300)
                let (delKeys, rest) = splitAt 100 keys
                let (updKeys, repKeys) = splitAt 100 rest
                mapM_ delete delKeys
                forM_ updKeys $ \k -> update k [BenchPersonAge =. 99]
                forM_ (zip repKeys (people 100)) $ \(k, person) ->
                    replace k (person { benchPersonAge = 42 })
                void $ selectList ([] :: [Filter BenchPerson]) []
            ]

        , bgroup "getManyKeys x100 (single round-trip vs N)"
            [ bench "pipeline (= ANY)" $ whnfIO $ p $ do
                cleanTablesPl
                keys <- mapM insert (people 100)
                void $ withReaderT projectBackend $ PgPipeline.getManyKeys keys
            , bench "simple (OR chain)" $ whnfIO $ s $ do
                cleanTablesSim
                keys <- mapM insert (people 100)
                void $ getMany keys
            ]

        , bgroup "single insert x100"
            [ bench "pipeline" $ whnfIO $ p $ cleanTablesPl >> forM_ (people 100) insert_
            , bench "simple"   $ whnfIO $ s $ cleanTablesSim >> forM_ (people 100) insert_
            ]

        , bgroup "insertMany x100"
            [ bench "pipeline" $ whnfIO $ p $ cleanTablesPl >> insertMany_ (people 100)
            , bench "simple"   $ whnfIO $ s $ cleanTablesSim >> insertMany_ (people 100)
            ]

        , bgroup "insertMany x1000"
            [ bench "pipeline" $ whnfIO $ p $ cleanTablesPl >> insertMany_ (people 1000)
            , bench "simple"   $ whnfIO $ s $ cleanTablesSim >> insertMany_ (people 1000)
            ]

        , bgroup "selectList x100"
            [ bench "pipeline" $ whnfIO $ p $ do
                cleanTablesPl >> insertMany_ (people 100)
                void $ selectList ([] :: [Filter BenchPerson]) []
            , bench "simple"   $ whnfIO $ s $ do
                cleanTablesSim >> insertMany_ (people 100)
                void $ selectList ([] :: [Filter BenchPerson]) []
            ]

        , bgroup "selectList filtered"
            [ bench "pipeline" $ whnfIO $ p $ do
                cleanTablesPl >> insertMany_ (people 100)
                void $ selectList [BenchPersonAge >. 50] []
            , bench "simple"   $ whnfIO $ s $ do
                cleanTablesSim >> insertMany_ (people 100)
                void $ selectList [BenchPersonAge >. 50] []
            ]

        , bgroup "select IN x20 (= ANY vs IN (?,?...))"
            [ bench "pipeline" $ whnfIO $ p $ do
                cleanTablesPl >> insertMany_ (people 100)
                let names = [T.pack $ "Person " <> show i | i <- [1..20 :: Int]]
                void $ selectList [BenchPersonName <-. names] []
            , bench "simple"   $ whnfIO $ s $ do
                cleanTablesSim >> insertMany_ (people 100)
                let names = [T.pack $ "Person " <> show i | i <- [1..20 :: Int]]
                void $ selectList [BenchPersonName <-. names] []
            ]

        -- The key pipelining benchmark: mapM get sends all queries
        -- before reading any results (Hedis-style lazy replies).
        -- Keys are pre-materialized (as Int64) to isolate the get path.
        , env (do rawKeys <- runSqlPool
                      (do cleanTablesSim
                          ks <- mapM insert (people 100)
                          _ <- liftIO $ evaluate (length ks)
                          return (map (\k -> fromSqlKey k) ks))
                      simplePool
                  evaluate rawKeys) $ \rawKeys ->
            bgroup "get by key x100 (pipelined reads)"
                [ bench "pipeline" $ whnfIO $ p $ do
                    let keys = map (toSqlKey . fromIntegral) rawKeys :: [Key BenchPerson]
                    results <- mapM get keys
                    -- Force all Maybe values (triggers the deferred reads)
                    liftIO $ forM_ results $ evaluate . fmap benchPersonAge
                , bench "simple"   $ whnfIO $ s $ do
                    let keys = map (toSqlKey . fromIntegral) rawKeys :: [Key BenchPerson]
                    results <- mapM get keys
                    liftIO $ forM_ results $ evaluate . fmap benchPersonAge
                ]

        -- Insert pipelining: mapM insert sends all INSERT RETURNING
        -- queries before reading any keys back.
        , bgroup "insert x100 (pipelined RETURNING)"
            [ bench "pipeline" $ whnfIO $ p $ do
                cleanTablesPl
                keys <- mapM insert (people 100)
                liftIO $ void $ evaluate (length keys)
            , bench "simple"   $ whnfIO $ s $ do
                cleanTablesSim
                keys <- mapM insert (people 100)
                liftIO $ void $ evaluate (length keys)
            ]

        , bgroup "update x100"
            [ bench "pipeline" $ whnfIO $ p $ do
                cleanTablesPl
                keys <- mapM insert (people 100)
                forM_ keys $ \k -> update k [BenchPersonAge =. 99]
            , bench "simple"   $ whnfIO $ s $ do
                cleanTablesSim
                keys <- mapM insert (people 100)
                forM_ keys $ \k -> update k [BenchPersonAge =. 99]
            ]

        , bgroup "delete x100"
            [ bench "pipeline" $ whnfIO $ p $ do
                cleanTablesPl
                keys <- mapM insert (people 100)
                forM_ keys delete
            , bench "simple"   $ whnfIO $ s $ do
                cleanTablesSim
                keys <- mapM insert (people 100)
                mapM_ delete keys
            ]

        , bgroup "upsert x100"
            [ bench "pipeline" $ whnfIO $ p $ do
                cleanTablesPl
                forM_ (people 100) $ \person -> upsert person [BenchPersonAge =. benchPersonAge person]
            , bench "simple"   $ whnfIO $ s $ do
                cleanTablesSim
                forM_ (people 100) $ \person -> upsert person [BenchPersonAge =. benchPersonAge person]
            ]

        , bgroup "replace x100"
            [ bench "pipeline" $ whnfIO $ p $ do
                cleanTablesPl
                keys <- mapM insert (people 100)
                forM_ (zip keys (people 100)) $ \(k, person) ->
                    replace k (person { benchPersonAge = 99 })
            , bench "simple"   $ whnfIO $ s $ do
                cleanTablesSim
                keys <- mapM insert (people 100)
                forM_ (zip keys (people 100)) $ \(k, person) ->
                    replace k (person { benchPersonAge = 99 })
            ]

        , bgroup "deleteWhere x100"
            [ bench "pipeline" $ whnfIO $ p $ do
                cleanTablesPl >> insertMany_ (people 100)
                forM_ [1..100 :: Int] $ \i ->
                    deleteWhere [BenchPersonName ==. T.pack ("Person " <> show i)]
            , bench "simple"   $ whnfIO $ s $ do
                cleanTablesSim >> insertMany_ (people 100)
                forM_ [1..100 :: Int] $ \i ->
                    deleteWhere [BenchPersonName ==. T.pack ("Person " <> show i)]
            ]
        ]
