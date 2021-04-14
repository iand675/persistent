{-# LANGUAGE TypeApplications, UndecidableInstances, ScopedTypeVariables #-}

module RenameTest where

import qualified Data.Map as Map
import qualified Data.Text as T
import Data.Time (getCurrentTime, Day, UTCTime(..))

import Init
import Database.Persist.Class.PersistQuery (PersistQueryAcquireRead)
import Database.Persist.Class.PersistStore (PersistBackend)

-- persistent used to not allow types with an "Id" suffix
-- this verifies that the issue is fixed
type TextId = Text

-- Test lower case names
share [mkPersist sqlSettings { mpsGeneric = True }, mkMigrate "migration"] [persistLowerCase|
-- This just tests that a field can be named "key"
KeyTable
    key Text
    deriving Eq Show

IdTable
    -- this used to have a default=CURRENT_DATE, but the test that uses it
    -- specifies that there is no default on this column. the default is
    -- failing MySQL and sqlite tests since they don't have shared overlap on
    -- an appropriate default for a date.
    Id   Day
    name Text
    -- This was added to test the ability to break a cycle
    -- getting rid of the Maybe should be a compilation failure
    keyTableEmbed IdTable Maybe
    deriving Eq Show

LowerCaseTable
    Id            sql=my_id
    fullName Text
    ExtraBlock
        foo bar
        baz
        bin
    ExtraBlock2
        something

RefTable
    someVal Int sql=something_else
    lct LowerCaseTableId
    text TextId
    UniqueRefTable someVal

-- Test a reference to a non-int Id
ForeignIdTable
    idId IdTableId
|]

cleanDB
    :: forall m.
    ( PersistQueryWrite m
    , PersistBackend (Backend m)
    )
    => m ()
cleanDB = do
  deleteWhere ([] :: [Filter (IdTableGeneric (BaseBackend (Backend m)))])
  deleteWhere ([] :: [Filter (LowerCaseTableGeneric (BaseBackend (Backend m)))])
  deleteWhere ([] :: [Filter (RefTableGeneric (BaseBackend (Backend m)))])

specsWith
    :: forall backend m.
    ( PersistStoreWrite (SqlTransaction backend m), PersistQueryRead (SqlTransaction backend m)
    , backend ~ BaseBackend backend
    , MonadUnliftIO m, MonadFail m
    , Eq (BackendKey backend)
    , BackendCompatible SqlBackend backend
    , PersistQueryAcquireRead (SqlTransaction backend m), Show (BackendKey backend), Ord (BackendKey backend))
    => RunDb backend m
    -> Spec
specsWith runDb = describe "rename specs" $ do
    describe "LowerCaseTable" $ do
        it "LowerCaseTable has the right sql name" $ do
            fieldDB (entityId (entityDef (Proxy @LowerCaseTable)))
                `shouldBe`
                    FieldNameDB "my_id"

    it "user specified id, insertKey, no default=" $ runDb $ do
        let rec2 = IdTable "Foo2" Nothing
        let rec1 = IdTable "Foo1" $ Just rec2
        let rec  = IdTable "Foo" $ Just rec1
        now <- rerunnableIO getCurrentTime
        let key = IdTableKey $ utctDay now
        insertKey key rec
        Just rec' <- get key
        rec' @== rec
        (Entity key' _):_ <- selectList ([] :: [Filter (IdTableGeneric backend)]) []
        key' @== key

    it "extra blocks" $
        entityExtra (entityDef (Nothing :: Maybe LowerCaseTable)) @?=
            Map.fromList
                [ ("ExtraBlock", map T.words ["foo bar", "baz", "bin"])
                , ("ExtraBlock2", map T.words ["something"])
                ]
