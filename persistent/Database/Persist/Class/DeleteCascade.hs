{-# LANGUAGE ExplicitForAll #-}
{-# LANGUAGE DefaultSignatures #-}
module Database.Persist.Class.DeleteCascade
    ( DeleteCascade (..)
    , deleteCascadeWhere
    ) where

import Data.Conduit
import qualified Data.Conduit.List as CL

import Database.Persist.Class.PersistStore
import Database.Persist.Class.PersistQuery
import Database.Persist.Class.PersistEntity
import Database.Persist.Internal.MonadPersist (MonadPersistWith(persistWith))

-- | For combinations of backends and entities that support
-- cascade-deletion. “Cascade-deletion” means that entries that depend on
-- other entries to be deleted will be deleted as well.
class (PersistStoreWrite m, PersistEntity record, PersistRecordBackend record m)-- BaseBackend (Backend m) ~ PersistEntityBackend record)
  => DeleteCascade record m where

    -- | Perform cascade-deletion of single database
    -- entry.
    deleteCascade :: Key record -> m ()

{-
class DeleteCascade record m => DeleteCascadeWhere record m where

  deleteCascadeWhere :: (DeleteCascade record m, PersistQueryWrite m)
                    => [Filter record] -> m ()
  default 
-}
-- | Cascade-deletion of entries satisfying given filters.
deleteCascadeWhere :: (PersistQueryAcquireRead m, DeleteCascade record m, PersistQueryWrite m) => [Filter record] -> m ()
deleteCascadeWhere filts = do
    srcRes <- selectKeysRes filts []
    persistWith srcRes (\src -> runConduit $ src .| CL.mapM_ deleteCascade)
