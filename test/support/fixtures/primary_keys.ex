# SPDX-FileCopyrightText: 2026 ash_lua contributors <https://github.com/ash-project/ash_lua/graphs/contributors>
#
# SPDX-License-Identifier: MIT

# Resources whose primary key is not a single `id`: one with a composite key, and
# one whose key includes the attribute it is multitenant by.
defmodule AshLua.Test.PrimaryKeys do
  @moduledoc false
  use Ash.Domain, otp_app: :ash_lua_primary_keys, validate_config_inclusion?: false

  resources do
    resource AshLua.Test.PrimaryKeys.Pair
    resource AshLua.Test.PrimaryKeys.OrgNote
  end
end

defmodule AshLua.Test.PrimaryKeys.Pair do
  @moduledoc false
  use Ash.Resource,
    domain: AshLua.Test.PrimaryKeys,
    data_layer: Ash.DataLayer.Ets

  ets do
    private? true
  end

  actions do
    defaults [:read, :destroy, create: [:a, :b, :title], update: [:title]]
  end

  attributes do
    attribute :a, :string, primary_key?: true, allow_nil?: false, public?: true
    attribute :b, :integer, primary_key?: true, allow_nil?: false, public?: true
    attribute :title, :string, public?: true
  end
end

defmodule AshLua.Test.PrimaryKeys.OrgNote do
  @moduledoc false
  use Ash.Resource,
    domain: AshLua.Test.PrimaryKeys,
    data_layer: Ash.DataLayer.Ets

  ets do
    private? true
  end

  actions do
    defaults [:read, :destroy, create: [:title], update: [:title]]
  end

  multitenancy do
    strategy :attribute
    attribute :org_id
  end

  attributes do
    uuid_primary_key :id
    attribute :org_id, :string, primary_key?: true, allow_nil?: false, public?: true
    attribute :title, :string, public?: true
  end
end
