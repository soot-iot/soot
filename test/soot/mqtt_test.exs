defmodule Soot.MQTTTest do
  # Soot.MQTT on ash_mqtt's in-memory transport, against soot_core's
  # in-memory resources.
  use ExUnit.Case, async: false

  alias AshMqtt.Runtime.Message
  alias AshMqtt.Runtime.Transport.Test, as: Transport
  alias Soot.Test.Fixtures.{Commands, Shadow}

  @moduletag capture_log: true

  setup do
    run = System.unique_integer([:positive])

    {:ok, tenant} =
      SootCore.Tenant.create("mqtt-#{run}", "MQTT #{run}", %{},
        actor: SootCore.Actors.system(:seed)
      )

    {:ok, device} =
      SootCore.Device.create_unprovisioned(tenant.id, "MQTT-#{run}", authorize?: false)

    device = Ash.Seed.update!(device, %{state: :operational})
    name = :"soot_mqtt_test_#{run}"

    on_exit(fn -> Application.delete_env(:soot_core, :shadow_desired_subscribers) end)

    {:ok, name: name, tenant: tenant, device: device, base: base(tenant.id, device.id)}
  end

  defp base(tenant_id, device_id), do: "tenants/#{tenant_id}/devices/#{device_id}"

  defp start(ctx, extra \\ []) do
    opts =
      [
        name: ctx.name,
        resources: [Shadow, Commands],
        transport: Transport,
        transport_opts: [notify: self()],
        retry_ms: 20
      ] ++ extra

    start_supervised!({Soot.MQTT, opts})
    assert_receive {:test_transport_connected, transport}, 1_000
    await(fn -> MapSet.size(Transport.subscriptions(transport)) == 2 end)
    transport
  end

  defp await(fun, attempts \\ 100) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition not met in time")
      true -> Process.sleep(10) && await(fun, attempts - 1)
    end
  end

  defp published(transport, topic) do
    transport |> Transport.published() |> Enum.filter(&(&1.topic == topic))
  end

  defp json(%Message{payload: payload}), do: JSON.decode!(payload)

  test "is not started without a :url" do
    assert Soot.MQTT.start_link(name: :soot_mqtt_unconfigured, resources: [Shadow]) == :ignore
    assert Soot.MQTT.start_link(name: :soot_mqtt_unconfigured, url: "") == :ignore
    refute Soot.MQTT.connected?(:soot_mqtt_unconfigured)

    assert Soot.MQTT.send_command(:soot_mqtt_unconfigured, Commands, :ping, %{
             tenant_id: "t",
             device_id: "d"
           }) == {:error, :disconnected}

    assert Soot.MQTT.publish_desired(:soot_mqtt_unconfigured, %{
             tenant_id: "t",
             device_id: "d",
             desired: %{}
           }) == {:error, :disconnected}
  end

  test "subscribes to the shadow topics devices publish on, unshared", ctx do
    transport = start(ctx, share_group: "a-long-random-secret")

    assert Transport.subscriptions(transport) ==
             MapSet.new([
               "tenants/+/devices/+/shadow/reported",
               "tenants/+/devices/+/shadow/get"
             ])

    assert Soot.MQTT.connected?(ctx.name)
  end

  test "a device's report lands in SootCore.DeviceShadow and it is sent the delta", ctx do
    {:ok, _} =
      SootCore.Shadows.put_desired(ctx.device.id, %{"identify" => true},
        actor: SootCore.Actors.admin(ctx.tenant.id)
      )

    transport = start(ctx)

    report = %{"identify" => false, "firmware_version" => "1.2.3", "undeclared" => 1}

    Transport.deliver(
      transport,
      Message.new(ctx.base <> "/shadow/reported", JSON.encode!(report), [])
    )

    await(fn -> published(transport, ctx.base <> "/shadow/delta") != [] end)
    assert [delta] = published(transport, ctx.base <> "/shadow/delta")
    assert json(delta) == %{"identify" => true}

    assert {:ok, %{reported: %{"identify" => false, "firmware_version" => "1.2.3"}}} =
             SootCore.Shadows.fetch(ctx.tenant.id, ctx.device.id)
  end

  test "a report under another tenant's topic is dropped", ctx do
    transport = start(ctx)
    foreign = base(Ash.UUID.generate(), ctx.device.id)

    Transport.deliver(
      transport,
      Message.new(foreign <> "/shadow/reported", ~s({"identify":true}), [])
    )

    Transport.deliver(transport, Message.new(ctx.base <> "/shadow/get", "", []))
    await(fn -> published(transport, ctx.base <> "/shadow/desired") != [] end)

    assert {:ok, %{reported: reported}} = SootCore.Shadows.fetch(ctx.tenant.id, ctx.device.id)
    assert reported == %{}
  end

  test "a device asking for its desired state is answered from the database", ctx do
    {:ok, _} =
      SootCore.Shadows.put_desired(ctx.device.id, %{"identify" => true, "other" => 1},
        actor: SootCore.Actors.admin(ctx.tenant.id)
      )

    transport = start(ctx)
    Transport.deliver(transport, Message.new(ctx.base <> "/shadow/get", "", []))

    await(fn -> published(transport, ctx.base <> "/shadow/desired") != [] end)
    assert [desired] = published(transport, ctx.base <> "/shadow/desired")
    assert json(desired) == %{"identify" => true}
  end

  describe "as a shadow_desired_subscribers entry" do
    def desired_changed(event, name), do: Soot.MQTT.publish_desired(name, event)

    test "put_desired publishes the declared attributes, retained, to that device", ctx do
      Application.put_env(:soot_core, :shadow_desired_subscribers, [
        {__MODULE__, :desired_changed, [ctx.name]}
      ])

      transport = start(ctx)

      {:ok, _} =
        SootCore.Shadows.put_desired(ctx.device.id, %{"identify" => true, "label" => "x"},
          actor: SootCore.Actors.admin(ctx.tenant.id)
        )

      assert [message] = published(transport, ctx.base <> "/shadow/desired")
      assert json(message) == %{"identify" => true}
      assert message.retain == true
      assert message.qos == 1
    end

    test "without a running runtime the change stands and nothing is raised", ctx do
      Application.put_env(:soot_core, :shadow_desired_subscribers, [
        {__MODULE__, :desired_changed, [ctx.name]}
      ])

      assert {:ok, %{desired: %{"identify" => true}}} =
               SootCore.Shadows.put_desired(ctx.device.id, %{"identify" => true},
                 actor: SootCore.Actors.admin(ctx.tenant.id)
               )
    end
  end

  describe "send_command/6" do
    test "publishes the command to the device and returns its reply", ctx do
      transport = start(ctx)
      topic = ctx.base <> "/cmd/ping"

      task =
        Task.async(fn -> Soot.MQTT.send_command(ctx.name, Commands, :ping, ctx.device) end)

      await(fn -> published(transport, topic) != [] end)
      [request] = published(transport, topic)
      assert String.starts_with?(request.response_topic, topic <> "/reply/")

      Transport.deliver(
        transport,
        Message.new(request.response_topic, ~s("pong"),
          correlation_data: request.correlation_data
        )
      )

      assert Task.await(task) == {:ok, "pong"}
    end

    test "takes a map with tenant and device id; no reply is a timeout", ctx do
      _transport = start(ctx)
      device = %{tenant_id: ctx.tenant.id, device_id: ctx.device.id}

      assert Soot.MQTT.send_command(ctx.name, Commands, :ping, device, nil, timeout: 50) ==
               {:error, :timeout}
    end

    test "a command without a reply returns once it is published", ctx do
      transport = start(ctx)
      assert Soot.MQTT.send_command(ctx.name, Commands, :reboot, ctx.device) == :ok
      assert [%Message{payload: ""}] = published(transport, ctx.base <> "/cmd/reboot")
    end

    test "refuses what is not a device", ctx do
      _transport = start(ctx)
      assert {:error, {:not_a_device, _}} = Soot.MQTT.send_command(ctx.name, Commands, :ping, %{})
    end
  end

  test "starts without a broker and connects once there is one", ctx do
    test = self()
    {:ok, reachable} = Agent.start_link(fn -> false end)

    connect = fn ->
      send(test, :attempt)
      if Agent.get(reachable, & &1), do: :ok, else: {:error, :econnrefused}
    end

    start_supervised!(
      {Soot.MQTT,
       name: ctx.name,
       resources: [Shadow, Commands],
       transport: Transport,
       transport_opts: [notify: self(), connect: connect],
       retry_ms: 20}
    )

    assert_receive :attempt, 1_000
    assert_receive :attempt, 1_000
    refute Soot.MQTT.connected?(ctx.name)

    assert Soot.MQTT.send_command(ctx.name, Commands, :reboot, ctx.device) ==
             {:error, :disconnected}

    Agent.update(reachable, fn _ -> true end)
    assert_receive {:test_transport_connected, _transport}, 1_000
    await(fn -> Soot.MQTT.connected?(ctx.name) end)
    assert Soot.MQTT.send_command(ctx.name, Commands, :reboot, ctx.device) == :ok
  end

  describe "transport_opts/1" do
    test "plain TCP with the backend user" do
      opts =
        Soot.MQTT.transport_opts(
          url: "mqtt://broker.internal",
          username: "backend",
          password: "secret"
        )

      assert opts[:host] == ~c"broker.internal"
      assert opts[:port] == 1883
      assert opts[:username] == "backend"
      assert opts[:password] == "secret"
      assert opts[:proto_ver] == :v5
      assert "backend-" <> _ = opts[:clientid]
      refute opts[:ssl]
    end

    test "TLS verifies the broker against the CA file and the host name" do
      opts =
        Soot.MQTT.transport_opts(
          url: "mqtts://broker.example.com:8884",
          cacertfile: "/pki/ca.pem",
          client_id: "node-1"
        )

      assert opts[:port] == 8884
      assert opts[:clientid] == "node-1"
      assert opts[:ssl] == true
      assert opts[:ssl_opts][:verify] == :verify_peer
      assert opts[:ssl_opts][:cacertfile] == "/pki/ca.pem"
      assert opts[:ssl_opts][:server_name_indication] == ~c"broker.example.com"
      refute Keyword.has_key?(opts, :username)
    end

    test "every connection gets its own client id" do
      a = Soot.MQTT.transport_opts(url: "mqtt://localhost")
      b = Soot.MQTT.transport_opts(url: "mqtt://localhost")
      assert a[:clientid] != b[:clientid]
    end

    test "refuses a URL that is not MQTT" do
      assert_raise ArgumentError, fn -> Soot.MQTT.transport_opts(url: "http://localhost") end
    end
  end
end
