module Database.Persist.Internal.MonadPersist where

import Control.Exception (Exception)
import Control.Monad.Trans (lift)
import Data.Conduit (ConduitT)
import Data.Acquire (Acquire)
import Control.Monad.Trans.Resource (ReleaseKey)

class PersistCore backend where
    data BackendKey backend

class (Monad m, PersistCore (Backend m)) => MonadPersist m where
    type Backend m :: *
    persistThrow :: Exception e => e -> m a

instance (MonadPersist m) => MonadPersist (ConduitT i o m) where
    type Backend (ConduitT i o m) = Backend m
    persistThrow = lift . persistThrow

-- TODO this is a crummy name
class MonadPersist m => MonadPersistResource m where
    persistAllocateAcquire :: Acquire a -> m (ReleaseKey, a)
    persistRelease :: ReleaseKey -> m ()

instance (MonadPersistResource m) => MonadPersistResource (ConduitT i o m) where
    persistAllocateAcquire = lift . persistAllocateAcquire
    persistRelease = lift . persistRelease

class MonadPersistWith m where
    persistWith :: Acquire a -> (a -> m b) -> m b

instance MonadPersistResource m => MonadPersistWith (ConduitT i o m) where
    persistWith aq f = do
        (k, a) <- persistAllocateAcquire aq
        result <- f a
        persistRelease k
        pure result

