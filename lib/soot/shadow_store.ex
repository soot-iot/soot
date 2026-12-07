defmodule Soot.ShadowStore do
  @moduledoc """
  `AshMqtt.Shadow.Store` over `SootCore.Shadows`: the shadow state
  `AshMqtt.Runtime.ShadowListener` reads and writes is the
  `SootCore.device_shadow/0` row of the device named by the topic.

  The topic's `:tenant_id` and `:device_id` are the soot_core ids of
  the tenant and the device (what a device uses as MQTT username and
  client id). `SootCore.Shadows` checks that the device exists in that
  tenant and is `:operational`; a report for any other device is
  dropped by the listener.

  A device has one shadow document pair. Every resource with an
  `mqtt_shadow` section reads and replaces that same pair, restricted
  to the attributes the section declares, so declare one shadow
  resource per device.

  `put_reported/3` may be called concurrently for one device (one
  shadow listener per backend node): `SootCore.Shadows.put_reported/3`
  creates the row once and each call replaces the reported document as
  a whole.
  """

  @behaviour AshMqtt.Shadow.Store

  @impl true
  def fetch(_resource, %{tenant_id: tenant_id, device_id: device_id}) do
    with {:ok, state} <- SootCore.Shadows.fetch(tenant_id, device_id) do
      {:ok, Map.take(state, [:desired, :reported])}
    end
  end

  def fetch(_resource, _vars), do: {:error, :tenant_and_device_required}

  @impl true
  def put_reported(_resource, %{tenant_id: tenant_id, device_id: device_id}, reported) do
    with {:ok, state} <- SootCore.Shadows.put_reported(tenant_id, device_id, reported) do
      {:ok, Map.take(state, [:desired, :reported])}
    end
  end

  def put_reported(_resource, _vars, _reported), do: {:error, :tenant_and_device_required}
end
