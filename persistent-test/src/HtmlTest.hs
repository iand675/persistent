{-# LANGUAGE DataKinds, UndecidableInstances #-}
{-# OPTIONS_GHC -Wno-unused-top-binds #-}
module HtmlTest (specsWith, cleanDB, htmlMigrate) where

import Data.Char (generalCategory, GeneralCategory(..))
import qualified Data.Text as T
import System.Random (randomIO, randomRIO, Random)
import Text.Blaze.Html
import Text.Blaze.Html.Renderer.Text

import Init
import Database.Persist.Class.PersistStore (PersistBackend)

-- Test lower case names
share [mkPersist persistSettings { mpsGeneric = True }, mkMigrate "htmlMigrate"] [persistLowerCase|
HtmlTable
    html Html
    deriving
|]

cleanDB :: (Runner m, PersistQueryWrite (SqlTransaction backend m), PersistBackend backend) => SqlTransaction backend m ()
cleanDB = do
  deleteWhere ([] :: [Filter (HtmlTableGeneric backend)])


specsWith
    :: (MonadUnliftIO m, Runner (SqlTransaction backend m), Show (BackendKey backend), Ord (BackendKey backend))
    => RunDb backend m
    -> Maybe (SqlTransaction backend m a)
    -> Spec
specsWith runConn mmigrate = describe "html" $ do
    it "works" $ asIO $ runConn $ do
        sequence_ mmigrate
        -- Ensure reading the data from the database works...
        sequence_ mmigrate

        replicateM_ 1000 $ do
            x <- rerunnableIO randomValue
            key <- insert $ HtmlTable x
            Just htmlTableY <- get key
            rerunnableIO $ do
                renderHtml x @?= renderHtml (htmlTableHtml htmlTableY)

randomValue :: IO Html
randomValue =
                preEscapedToMarkup
              . T.pack
              . filter ((`notElem` forbidden) . generalCategory)
              . filter (<= '\xFFFF') -- only BMP
              . filter (/= '\0')     -- no nulls
         <$> randomIOs
    where forbidden = [NotAssigned, PrivateUse]

randomIOs :: Random a => IO [a]
randomIOs = do
    len <- randomRIO (0, 20)
    replicateM len randomIO
