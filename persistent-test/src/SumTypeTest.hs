{-# LANGUAGE StandaloneDeriving #-}
{-# LANGUAGE UndecidableInstances #-}
{-# OPTIONS_GHC -Wno-unused-top-binds #-}
module SumTypeTest (specsWith, sumTypeMigrate) where

import qualified Data.Text as T

import Database.Persist.TH
import Init
import Control.Monad.Trans.Resource (ResourceT)
import Database.Persist.Class.PersistStore (PersistBackend)

share [mkPersist persistSettings { mpsGeneric = True }, mkMigrate "sumTypeMigrate"] [persistLowerCase|
Bicycle
    brand T.Text
Car
    make T.Text
    model T.Text
+Vehicle
    bicycle BicycleId
    car CarId
|]

-- This is needed for mpsGeneric = True
-- The typical persistent user sets mpsGeneric = False
-- https://ghc.haskell.org/trac/ghc/ticket/8100
deriving instance Show (BackendKey backend) => Show (VehicleGeneric backend)
deriving instance Eq (BackendKey backend) => Eq (VehicleGeneric backend)

specsWith
    ::
    ( PersistQueryWrite (SqlTransaction backend m)
    , BaseBackend backend ~ backend
    , PersistBackend backend
    , MonadIO m, MonadFail m
    )
    => RunDb backend m
    -> Maybe (SqlTransaction backend m a)
    -- ^ Optional migrations for SQL backends
    -> Spec
specsWith runDb mmigrate = describe "sum types" $
    it "works" $ asIO $ runDb $ do
        sequence_ mmigrate
        car1 <- insert $ Car "Ford" "Thunderbird"
        car2 <- insert $ Car "Kia" "Rio"
        bike1 <- insert $ Bicycle "Shwinn"

        vc1 <- insert $ VehicleCarSum car1
        vc2 <- insert $ VehicleCarSum car2
        vb1 <- insert $ VehicleBicycleSum bike1

        x1 <- get vc1
        rerunnableIO $ x1 @?= Just (VehicleCarSum car1)

        x2 <- get vc2
        rerunnableIO $ x2 @?= Just (VehicleCarSum car2)

        x3 <- get vb1
        rerunnableIO $ x3 @?= Just (VehicleBicycleSum bike1)
