defmodule Soot.MQTT do
  @moduledoc """
  The backend's side of MQTT: one broker connection and, on it, what
  `ash_mqtt` and `soot_core` need joined together.

    * `AshMqtt.Runtime.ShadowListener` with `Soot.ShadowStore`: what a
      device reports lands in its `SootCore.device_shadow/0` row, the
      device is sent the delta to its desired state and is answered
      when it asks for the desired state.
    * `publish_desired/2`: publishes a changed desired state to the
      device. Registered with `soot_core` as a
      `shadow_desired_subscribers` entry, it runs after every
      `SootCore.Shadows.put_desired/3`.
    * `AshMqtt.Runtime.Listener` for the resources that declare
      `action`s (requests devices send and the backend answers).
    * `send_command/6`: sends a declared `command` to a device and
      waits for its reply.

  `mix soot.install` generates `<App>.Mqtt` around this module, puts it
  into the supervision tree and writes its configuration; the options
  below are what that configuration may hold.

  ## Options

    * `:name` — required. The name the process is registered under and
      the first argument of the functions here (`<App>.Mqtt`).
    * `:url` — `mqtt://host:1883` or `mqtts://host:8883` (`tcp://` and
      `ssl://` are accepted too). Without it nothing is started
      (`start_link/1` returns `:ignore`).
    * `:resources` — the resources with `mqtt` / `mqtt_shadow`
      sections. Listeners are only started for what they declare.
    * `:username`, `:password` — the backend's broker user. It needs
      every topic of the resources; the broker-config generators call
      it a backend user (`--backend-user`).
    * `:cacertfile` — CA certificates the broker's certificate is
      verified against on an `mqtts` URL. Default: the operating
      system's store. The broker's certificate must carry the host
      name of the URL.
    * `:certfile`, `:keyfile` — a client certificate for the backend,
      if the broker asks for one.
    * `:share_group` — a shared-subscription group for the action
      listener. Set the same value on every node of a cluster so each
      request is served once; on Mosquitto it has to be a long random
      secret (see `AshMqtt.Runtime.Listener`). The shadow listener
      never shares: every node stores every report, in order.
    * `:client_id` — default `backend-<random>`; must be unique per
      connection.
    * `:store` — the `AshMqtt.Shadow.Store`, default `Soot.ShadowStore`.
    * `:transport`, `:transport_opts` — replace the transport
      (`AshMqtt.Runtime.Transport.EMQTT`) and its options altogether.
    * `:retry_ms` — delay before another attempt when the runtime could
      not be started or stopped (default 5000).

  ## When the broker is away

  The application starts whether or not the broker can be reached: the
  connection is made in the background and retried every `:retry_ms`.
  Once connected, `AshMqtt.Runtime.Client` reconnects by itself. While
  there is no connection `send_command/6` returns
  `{:error, :disconnected}` and a changed desired state is not
  published; nothing is queued. The desired state is in the database
  either way, and a device asks for it (`<base>/get`) each time it
  connects.
  """

  use GenServer

  require Logger

  alias AshMqtt.BrokerConfig
  alias AshMqtt.Runtime
  alias AshMqtt.Runtime.{Client, Listener, ShadowListener}

  @default_retry_ms 5_000

  @type name :: atom()

  @doc false
  def child_spec(opts) do
    %{
      id: Keyword.fetch!(opts, :name),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  @doc "Start the runtime. Returns `:ignore` when no `:url` (or `:transport`) is configured."
  @spec start_link(keyword()) :: GenServer.on_start() | :ignore
  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)

    if configured?(opts) do
      GenServer.start_link(__MODULE__, opts, name: name)
    else
      :ignore
    end
  end

  defp configured?(opts), do: opts[:url] not in [nil, ""] or opts[:transport] != nil

  @doc "The registered name of the `AshMqtt.Runtime.Client` of `name`."
  @spec client(name()) :: atom()
  def client(name), do: Module.concat(name, Client)

  @doc "Whether the backend is connected to the broker right now."
  @spec connected?(name()) :: boolean()
  def connected?(name) do
    Client.connected?(client(name))
  catch
    :exit, _ -> false
  end

  @doc """
  Send the declared command `command` of `resource` to a device.

  `device` names the device: a `SootCore.device/0` record or any map
  with `:tenant_id` and `:device_id` (or `:id`). `payload` is encoded
  in the command's `payload_format` (`nil` for `:empty`).

  Returns what `AshMqtt.Runtime.send_command/6` returns: `:ok` for a
  command without a reply, `{:ok, reply}` with the device's decoded
  reply, `{:error, :timeout}` when the device did not answer in the
  declared time (`timeout:` in `opts` overrides it), and
  `{:error, :disconnected}` when the backend has no broker connection.
  """
  @spec send_command(name(), module(), atom(), map(), term(), keyword()) ::
          :ok | {:ok, term()} | {:error, term()}
  def send_command(name, resource, command, device, payload \\ nil, opts \\ []) do
    with {:ok, vars} <- vars(device) do
      Runtime.send_command(client(name), resource, command, vars, payload, opts)
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :disconnected}
  end

  @doc """
  Publish a desired state to the device it belongs to, on the
  `desired` topic of every configured shadow resource.

  `event` is what `SootCore.DeviceShadow.Notifier` hands a subscriber:
  a map with `:tenant_id`, `:device_id` and `:desired`. Each resource
  gets the keys its `desired_attributes` list (all of them when it
  lists none).

  Returns `:ok`, or `{:error, reason}` when something was not
  published; `{:error, :disconnected}` when the runtime is not running
  or not connected.
  """
  @spec publish_desired(name(), map()) :: :ok | {:error, term()}
  def publish_desired(name, %{tenant_id: tenant_id, device_id: device_id, desired: desired}) do
    vars = %{tenant_id: tenant_id, device_id: device_id}

    case shadow_resources(name) do
      [] -> {:error, :disconnected}
      resources -> publish_desired(name, resources, vars, device_id, desired || %{})
    end
  catch
    :exit, _ -> {:error, :disconnected}
  end

  defp publish_desired(name, resources, vars, device_id, desired) do
    Enum.reduce(resources, :ok, fn resource, result ->
      document = restrict(desired, resource)

      case ShadowListener.publish_desired(client(name), resource, vars, document) do
        :ok ->
          result

        {:error, reason} ->
          Logger.warning(
            "#{inspect(name)}: desired state of device #{device_id} not published " <>
              "for #{inspect(resource)}: #{inspect(reason)}"
          )

          {:error, reason}
      end
    end)
  end

  # Read without asking the process: it is busy while a connection
  # attempt is under way, and absent in a mix task.
  defp shadow_resources(name), do: :persistent_term.get({__MODULE__, name}, [])

  defp restrict(desired, resource) do
    desired = Map.new(desired, fn {key, value} -> {to_string(key), value} end)

    case AshMqtt.Shadow.Info.mqtt_shadow_desired_attributes(resource) do
      {:ok, [_ | _] = attributes} -> Map.take(desired, Enum.map(attributes, &to_string/1))
      _ -> desired
    end
  end

  defp vars(%{tenant_id: tenant_id, device_id: device_id})
       when is_binary(tenant_id) and is_binary(device_id),
       do: {:ok, %{tenant_id: tenant_id, device_id: device_id}}

  defp vars(%{tenant_id: tenant_id, id: device_id})
       when is_binary(tenant_id) and is_binary(device_id),
       do: {:ok, %{tenant_id: tenant_id, device_id: device_id}}

  defp vars(other), do: {:error, {:not_a_device, other}}

  # ─── connection options ───────────────────────────────────────────────

  @doc """
  The `:emqtt` options for a configuration (see the module
  documentation), as `AshMqtt.Runtime.Transport.EMQTT` takes them.
  """
  @spec transport_opts(keyword()) :: keyword()
  def transport_opts(opts) do
    uri = URI.parse(Keyword.fetch!(opts, :url))

    tls? =
      case uri.scheme do
        scheme when scheme in ["mqtts", "ssl", "tls"] -> true
        scheme when scheme in ["mqtt", "tcp"] -> false
        other -> raise ArgumentError, "unsupported MQTT URL scheme #{inspect(other)} in :url"
      end

    host = uri.host || raise ArgumentError, ":url has no host: #{inspect(opts[:url])}"

    [
      host: String.to_charlist(host),
      port: uri.port || if(tls?, do: 8883, else: 1883),
      clientid: opts[:client_id] || "backend-" <> random_hex(8),
      proto_ver: :v5,
      clean_start: true,
      keepalive: 30
    ]
    |> put_present(:username, opts[:username])
    |> put_present(:password, opts[:password])
    |> Kernel.++(if tls?, do: [ssl: true, ssl_opts: ssl_opts(host, opts)], else: [])
  end

  defp ssl_opts(host, opts) do
    trust =
      case opts[:cacertfile] do
        file when is_binary(file) and file != "" -> [cacertfile: file]
        _ -> [cacerts: :public_key.cacerts_get()]
      end

    [
      verify: :verify_peer,
      server_name_indication: String.to_charlist(host),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]
    |> Kernel.++(trust)
    |> put_present(:certfile, opts[:certfile])
    |> put_present(:keyfile, opts[:keyfile])
  end

  defp put_present(keyword, _key, value) when value in [nil, ""], do: keyword
  defp put_present(keyword, key, value), do: Keyword.put(keyword, key, value)

  defp random_hex(bytes), do: bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  # ─── process ──────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    name = Keyword.fetch!(opts, :name)
    resources = Keyword.get(opts, :resources, [])

    state = %{
      name: name,
      opts: opts,
      shadows: Enum.filter(resources, &BrokerConfig.uses_shadow_extension?/1),
      actions: Enum.filter(resources, &(BrokerConfig.actions(&1) != [])),
      retry_ms: Keyword.get(opts, :retry_ms, @default_retry_ms),
      supervisor: nil,
      waiting?: false
    }

    :persistent_term.put({__MODULE__, name}, state.shadows)
    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state), do: {:noreply, connect(state)}

  @impl true
  def handle_info(:connect, %{supervisor: nil} = state), do: {:noreply, connect(state)}

  def handle_info({:EXIT, pid, reason}, %{supervisor: pid} = state) do
    Logger.warning(
      "#{inspect(state.name)}: MQTT runtime stopped (#{inspect(reason)}); " <>
        "starting it again in #{state.retry_ms} ms"
    )

    Process.send_after(self(), :connect, state.retry_ms)
    {:noreply, %{state | supervisor: nil}}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    :persistent_term.erase({__MODULE__, state.name})
    if is_pid(state.supervisor), do: Supervisor.stop(state.supervisor, :shutdown)
    :ok
  catch
    :exit, _ -> :ok
  end

  defp connect(state) do
    # Any failed child takes the others with it; this process starts
    # the whole set again after the delay.
    case Supervisor.start_link(children(state), strategy: :one_for_all, max_restarts: 0) do
      {:ok, pid} ->
        Logger.info("#{inspect(state.name)}: connected to the MQTT broker")
        %{state | supervisor: pid, waiting?: false}

      {:error, reason} ->
        # Said once per outage, not once per attempt.
        if !state.waiting? do
          Logger.warning(
            "#{inspect(state.name)}: no MQTT broker connection (#{inspect(brief(reason))}); " <>
              "retrying every #{state.retry_ms} ms"
          )
        end

        Process.send_after(self(), :connect, state.retry_ms)
        %{state | supervisor: nil, waiting?: true}
    end
  end

  defp brief({:shutdown, {:failed_to_start_child, child, reason}}), do: {child, reason}
  defp brief(reason), do: reason

  defp children(state) do
    opts = state.opts
    client = client(state.name)

    client_opts = [
      name: client,
      transport: Keyword.get(opts, :transport, Runtime.Transport.EMQTT),
      transport_opts: Keyword.get_lazy(opts, :transport_opts, fn -> transport_opts(opts) end)
    ]

    share_group =
      case opts[:share_group] do
        group when is_binary(group) and group != "" -> group
        _ -> false
      end

    [Supervisor.child_spec({Client, client_opts}, id: :client)] ++
      listener(state.actions, client, share_group) ++
      shadow_listener(state.shadows, client, Keyword.get(opts, :store, Soot.ShadowStore))
  end

  defp listener([], _client, _share_group), do: []

  defp listener(resources, client, share_group) do
    [
      Supervisor.child_spec(
        {Listener, resources: resources, client: client, share_group: share_group},
        id: :actions
      )
    ]
  end

  defp shadow_listener([], _client, _store), do: []

  defp shadow_listener(resources, client, store) do
    [
      Supervisor.child_spec(
        {ShadowListener, resources: resources, client: client, store: store},
        id: :shadows
      )
    ]
  end
end
