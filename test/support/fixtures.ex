defmodule Soot.Test.Fixtures.Domain do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource Soot.Test.Fixtures.Device
    resource Soot.Test.Fixtures.Shadow
    resource Soot.Test.Fixtures.Commands
    resource Soot.Test.Fixtures.Actions
  end
end

defmodule Soot.Test.Fixtures.Device do
  @moduledoc false

  use Ash.Resource,
    domain: Soot.Test.Fixtures.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshMqtt.Resource]

  attributes do
    uuid_primary_key :id
  end

  actions do
    defaults [:read, :destroy, :create]
  end

  mqtt do
    topic("tenants/:tenant_id/devices/:device_id/up", as: :up, direction: :outbound)
  end
end

# The shapes `mix soot.install --example` generates.
defmodule Soot.Test.Fixtures.Shadow do
  @moduledoc false

  use Ash.Resource,
    domain: Soot.Test.Fixtures.Domain,
    extensions: [AshMqtt.Shadow]

  mqtt_shadow do
    base "tenants/:tenant_id/devices/:device_id/shadow"
    as :device_shadow
    qos 1
    retain true
    payload_format :json
    acl :device_owned

    desired_attributes [:identify]
    reported_attributes [:identify, :firmware_version, :uptime_s]
  end

  attributes do
    uuid_primary_key :id
  end
end

defmodule Soot.Test.Fixtures.Commands do
  @moduledoc false

  use Ash.Resource,
    domain: Soot.Test.Fixtures.Domain,
    extensions: [AshMqtt.Resource]

  mqtt do
    qos 1
    payload_format :json

    command :ping,
      topic: "tenants/:tenant_id/devices/:device_id/cmd/ping",
      reply: true,
      timeout: 1_000

    command :reboot,
      topic: "tenants/:tenant_id/devices/:device_id/cmd/reboot",
      payload_format: :empty
  end

  attributes do
    uuid_primary_key :id
  end
end

# A request a device sends and the backend serves.
defmodule Soot.Test.Fixtures.Actions do
  @moduledoc false

  use Ash.Resource,
    domain: Soot.Test.Fixtures.Domain,
    extensions: [AshMqtt.Resource]

  mqtt do
    qos 1
    payload_format :json

    action :echo,
      topic: "tenants/:tenant_id/devices/:device_id/actions/echo",
      reply: true,
      timeout: 1_000
  end

  actions do
    action :echo, :map do
      argument :device_id, :string, allow_nil?: false
      argument :text, :string, allow_nil?: false

      run fn input, _context ->
        {:ok, %{device_id: input.arguments.device_id, text: input.arguments.text}}
      end
    end
  end

  attributes do
    uuid_primary_key :id
  end
end

# Stands in for the `<App>.Accounts.User` a host project gets from
# `ash_authentication.install` + `mix soot.install`; `mix soot.seed`
# looks it up under the application's namespace.
defmodule Soot.Accounts do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource Soot.Accounts.User
  end
end

defmodule Soot.Accounts.User do
  @moduledoc false

  use Ash.Resource,
    domain: Soot.Accounts,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer]

  attributes do
    uuid_primary_key :id
    attribute :email, :ci_string, allow_nil?: false, public?: true
    attribute :role, :atom, default: :admin, public?: true
    attribute :tenant_id, :uuid, public?: true
  end

  identities do
    identity :unique_email, [:email], pre_check_with: Soot.Accounts
  end

  actions do
    defaults [:read]

    create :register_admin do
      argument :email, :ci_string, allow_nil?: false
      argument :tenant_id, :uuid, allow_nil?: false

      change set_attribute(:email, arg(:email))
      change set_attribute(:role, :admin)
      change set_attribute(:tenant_id, arg(:tenant_id))

      upsert? true
      upsert_identity :unique_email
    end
  end

  policies do
    policy always() do
      authorize_if actor_attribute_equals(:part, :seed)
    end
  end
end
