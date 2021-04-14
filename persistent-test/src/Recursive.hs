{-# LANGUAGE UndecidableInstances, ScopedTypeVariables, PartialTypeSignatures #-}
{-# OPTIONS_GHC -Wno-unused-top-binds #-}
module Recursive (specsWith, recursiveMigrate, cleanup) where

import Init
import Database.Persist.Class.PersistStore (PersistBackend)

share [mkPersist sqlSettings { mpsGeneric = True }, mkMigrate "recursiveMigrate"] [persistLowerCase|
SubType
  object [MenuObject]
  deriving Show Eq
MenuObject
  sub SubType Maybe
  deriving Show Eq
|]

cleanup
    :: forall m. (PersistStoreWrite m, PersistQueryWrite m, Show (BackendKey (Backend m)), Ord (BackendKey (Backend m)), PersistCore (BaseBackend (Backend m)), Ord (BackendKey (BaseBackend (Backend m))), Show (BackendKey (BaseBackend (Backend m))), PersistField (BackendKey (BaseBackend (Backend m))))
    => m ()
cleanup = do
  deleteWhere ([] :: [Filter (MenuObjectGeneric _)])
  deleteWhere ([] :: [Filter (SubTypeGeneric _)])

specsWith
    ::
    ( MonadUnliftIO m
    , PersistStoreWrite (SqlTransaction backend m), PersistCore (BaseBackend backend), PersistField (BackendKey (BaseBackend backend)), Show (BackendKey (BaseBackend backend)), Ord (BackendKey (BaseBackend backend)))
    => RunDb backend m
    -> Spec
specsWith runDb = describe "recursive definitions" $ do
  it "mutually recursive" $ runDb $ do
    let m1 = MenuObject $ Just $ SubType []
    let m2 = MenuObject $ Just $ SubType [m1]
    let m3 = MenuObject $ Just $ SubType [m2]
    k3 <- insert m3
    m3' <- get k3
    m3' @== Just m3
