module Database.Persist.SqlBackend.Internal.InsertSqlResult where

import Data.Text (Text)
import Database.Persist.Types.Base (PersistValue)

data InsertSqlResult
    = ISRSingle Text
    | ISRInsertGet Text Text
    | ISRManyKeys Text [PersistValue]
    | ISRSingleCustom Text [PersistValue]
    -- ^ Like 'ISRSingle' but carries a custom parameter list instead of
    -- using the default flattened row-major values. This allows backends
    -- to rearrange parameters (e.g. column-major arrays for @UNNEST@).
    --
    -- @since 2.18.2
