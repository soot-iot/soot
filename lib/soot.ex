defmodule Soot do
  @moduledoc """
  Soot: an IoT framework on Ash.

  The framework's functionality lives in its libraries; `libraries/0`
  lists them. This package is the top of the stack and ships:

    * `mix soot.install`: composes every library's igniter installer
      into a Phoenix project and adds the configuration that belongs to
      none of them.
    * `mix soot.seed`: a default tenant and admin user, and with
      `--demo` a batch of devices ready to enroll.
    * `mix soot.broker.gen_config`: Mosquitto and EMQX ACLs from the
      project's MQTT-using resources.
    * `mix soot.broker.push_emqx`: loads the EMQX rules into a running
      broker.
    * `mix soot.gen.phoenix_test`: a `phoenix_test` suite for the
      generated project.
    * `Soot.MQTT` and `Soot.ShadowStore`: the backend's MQTT
      connection, joining `ash_mqtt`'s runtime (shadow listener, action
      listener, commands) to `soot_core`'s device shadows. The
      installer generates `<App>.Mqtt` around it.

  The repository also holds the end-to-end integration test
  (`scripts/integration_e2e.sh`) and the design documents (`docs/`).

  Each `libraries/0` entry is keyed by the library's app name and
  carries:

    * `:module`: the library's top-level module, which
      `extensions_loaded?/0` probes.
    * `:role`: a short description.
    * `:standalone?`: true for libraries that make sense outside the
      framework (the `ash_*` packages).
    * `:optional?`: true for libraries `:soot` does not depend on
      (`ash_jwt`, a JWT bearer-token plug for deployments that do not
      use mTLS). `extensions_loaded?/0` skips them.
  """

  @libraries %{
    ash_pki: %{module: AshPki, role: "PKI primitives", standalone?: true},
    ash_mqtt: %{module: AshMqtt, role: "MQTT as Ash transport", standalone?: true},
    ash_jwt: %{
      module: AshJwt,
      role: "JWT bearer-token plug",
      standalone?: true,
      optional?: true
    },
    soot_core: %{module: SootCore, role: "Tenants, devices, batches, enrollment"},
    soot_telemetry: %{module: SootTelemetry, role: "Telemetry streams + ingest"},
    soot_segments: %{module: SootSegments, role: "Materialized rollups"},
    soot_contracts: %{module: SootContracts, role: "Device-facing contract bundles"},
    soot_admin: %{module: SootAdmin, role: "Cinder admin building blocks"}
  }

  @doc "Return the constituent libraries with their roles."
  @spec libraries() :: %{atom() => map()}
  def libraries, do: @libraries

  @doc """
  Are the (non-optional) constituent libraries all loaded?

  Skips entries flagged `optional?: true` — those are not compile-time
  dependencies of `:soot` and aren't expected to be loaded.
  """
  @spec extensions_loaded?() :: boolean()
  def extensions_loaded? do
    @libraries
    |> Enum.reject(fn {_, meta} -> Map.get(meta, :optional?, false) end)
    |> Enum.all?(fn {_, %{module: m}} -> Code.ensure_loaded?(m) end)
  end
end
