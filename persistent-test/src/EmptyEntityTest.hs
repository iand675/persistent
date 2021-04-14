{-# LANGUAGE UndecidableInstances #-}
{-# OPTIONS_GHC -Wno-unused-top-binds #-}
module EmptyEntityTest (specsWith, migration, cleanDB) where

import Database.Persist.Sql
import Database.Persist.TH

import Init

-- Test lower case names
share [mkPersist sqlSettings { mpsGeneric = True }, mkMigrate "migration"] [persistLowerCase|
EmptyEntity
|]

cleanDB
    :: forall m backend.
    ( PersistQueryWrite (SqlTransaction backend m)
    , PersistStoreWrite (SqlTransaction backend m)
    , BackendCompatible SqlBackend backend
    , PersistCore (BaseBackend backend), PersistField (BackendKey (BaseBackend backend)), Show (BackendKey (BaseBackend backend)), Ord (BackendKey (BaseBackend backend)))
    => SqlTransaction backend m ()
cleanDB = deleteWhere ([] :: [Filter (EmptyEntityGeneric backend)])

specsWith
    :: (Runner (SqlTransaction backend m), Show (BackendKey backend), Ord (BackendKey backend))
    => RunDb backend m
    -> Maybe (SqlTransaction backend m a)
    -> Spec
specsWith runConn mmigrate = describe "empty entity" $
    it "inserts" $ asIO $ runConn $ do
        sequence_ mmigrate
        -- Ensure reading the data from the database works...
        sequence_ mmigrate
        x <- insert EmptyEntity
        Just EmptyEntity <- get x
        return ()
