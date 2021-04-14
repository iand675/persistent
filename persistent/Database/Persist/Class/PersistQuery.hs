{-# LANGUAGE ExplicitForAll #-}
{-# LANGUAGE DefaultSignatures #-}
module Database.Persist.Class.PersistQuery
    ( PersistQueryRead (..)
    , PersistQueryWrite (..)
    , PersistQueryAcquireRead (..)
    , PersistQuerySelect (..)
    , MonadPersistResource(..)
    ) where

import Data.Acquire (Acquire)
import Data.Conduit (ConduitM, (.|), await, runConduit)
import qualified Data.Conduit.List as CL

import Database.Persist.Class.PersistStore
import Database.Persist.Class.PersistEntity
import Database.Persist.Internal.MonadPersist
import Control.Monad.Trans (lift)

class MonadPersistWith m => PersistQueryAcquireRead m where
    -- | Get all records matching the given criterion in the specified order.
    -- Returns also the identifiers.
    selectSourceRes
           :: forall record. (PersistRecordBackend record m)
           => [Filter record]
           -> [SelectOpt record]
           -> m (Acquire (ConduitM () (Entity record) m ()))

    -- | Get the 'Key's of all records matching the given criterion.
    selectKeysRes
        :: forall record. (PersistRecordBackend record m)
        => [Filter record]
        -> [SelectOpt record]
        -> m (Acquire (ConduitM () (Key record) m ()))

-- | Backends supporting conditional read operations.
class (PersistCore (Backend m), PersistStoreRead m) => PersistQueryRead m where

    -- | Get just the first record for the criterion.
    selectFirst :: forall record. (PersistRecordBackend record m)
                => [Filter record]
                -> [SelectOpt record]
                -> m (Maybe (Entity record))
    default selectFirst :: (MonadPersistWith m, PersistQueryAcquireRead m, PersistRecordBackend record m) 
                        => [Filter record]
                        -> [SelectOpt record]
                        -> m (Maybe (Entity record))
    selectFirst filts opts = do
        srcRes <- selectSourceRes filts (LimitTo 1 : opts)
        persistWith srcRes (\src -> runConduit $ src .| await)


    -- | The total number of records fulfilling the given criterion.
    count :: forall record. (PersistRecordBackend record m)
          => [Filter record] -> m Int

    -- | Check if there is at least one record fulfilling the given criterion.
    --
    -- @since 2.11
    exists :: forall record. (PersistRecordBackend record m)
           => [Filter record] -> m Bool

-- | Backends supporting conditional write operations
class (PersistQueryRead m, PersistStoreWrite m) => PersistQueryWrite m where
    -- | Update individual fields on any record matching the given criterion.
    updateWhere :: forall record. (PersistRecordBackend record m)
                => [Filter record] -> [Update record] -> m ()

    -- | Delete all records matching the given criterion.
    deleteWhere :: forall record. (PersistRecordBackend record m)
                => [Filter record] -> m ()


class PersistQuerySelect m where
    -- | Get all records matching the given criterion in the specified order.
    -- Returns also the identifiers.
    selectSource
        :: forall record. PersistRecordBackend record m 
        => [Filter record]
        -> [SelectOpt record]
        -> ConduitM () (Entity record) m ()
    default selectSource :: (PersistQueryAcquireRead m, PersistQueryRead m, MonadPersistResource m, PersistRecordBackend record m)
                         => [Filter record]
                         -> [SelectOpt record]
                         -> ConduitM () (Entity record) m ()
    selectSource filts opts = do
        srcRes <- lift $ selectSourceRes filts opts
        (releaseKey, src) <- lift $ persistAllocateAcquire srcRes
        src
        lift $ persistRelease releaseKey

    -- | Get the 'Key's of all records matching the given criterion.
    selectKeys 
        :: forall record. (PersistRecordBackend record m)
        => [Filter record]
        -> [SelectOpt record]
        -> ConduitM () (Key record) m ()
    default selectKeys :: (PersistQueryAcquireRead m, PersistQueryRead m, MonadPersistResource m, PersistRecordBackend record m)
                       => [Filter record]
                       -> [SelectOpt record]
                       -> ConduitM () (Key record) m ()
    selectKeys filts opts = do
        srcRes <- lift $ selectKeysRes filts opts
        (releaseKey, src) <- lift $ persistAllocateAcquire srcRes
        src
        lift $ persistRelease releaseKey

    -- | Call 'selectSource' but return the result as a list.
    selectList
        :: forall record. (PersistRecordBackend record m)
        => [Filter record]
        -> [SelectOpt record]
        -> m [Entity record]
    default selectList :: (PersistRecordBackend record m, PersistQueryAcquireRead m, PersistQueryRead m)
        => [Filter record]
        -> [SelectOpt record]
        -> m [Entity record]
    selectList filts opts = do
        srcRes <- selectSourceRes filts opts
        persistWith srcRes $ \src -> runConduit (src .| CL.consume)

    -- | Call 'selectKeys' but return the result as a list.
    selectKeysList
        :: forall record. (PersistRecordBackend record m)
        => [Filter record]
        -> [SelectOpt record]
        -> m [Key record]
    default selectKeysList 
        :: (Monad m, PersistQueryAcquireRead m, PersistRecordBackend record m)
        => [Filter record]
        -> [SelectOpt record]
        -> m [Key record]
    selectKeysList filts opts = do
        srcRes <- selectKeysRes filts opts
        persistWith srcRes (\src -> runConduit $ src .| CL.consume)
