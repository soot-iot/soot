defmodule Mix.Tasks.Soot.Broker.GenConfig do
  @shortdoc "Render Mosquitto and EMQX ACLs from MQTT-using resources"

  @moduledoc """
  Runs `ash_mqtt`'s broker config generators for Mosquitto and EMQX in
  one command, for devices that authenticate with the certificate
  enrollment gave them.

      mix soot.broker.gen_config \\
            [--out priv/broker] \\
            [--resource MyApp.Devices.DeviceShadow \\
             --resource MyApp.Devices.DeviceCommands] \\
            [--backend-user backend] \\
            [--identity certificate|credentials] [--omit-unenforceable] \\
            [--mosquitto-only | --emqx-only] \\
            [--mosquitto-template priv/templates/mosquitto.conf.eex \\
             --ca-file priv/pki/trust_bundle.pem \\
             --cert-file priv/pki/server_chain.pem \\
             --key-file priv/pki/server_key.pem \\
             --acl-file priv/broker/mosquitto.acl \\
             --password-file priv/broker/mosquitto.passwd \\
             --backend-listener "1883 127.0.0.1" \\
             --persistence-dir priv/broker/mosquitto-data] \\
            [--broker-dir /mosquitto/config/soot \\
             --server-cert priv/pki/server_chain.pem \\
             --server-key priv/pki/server_key.pem \\
             --ca priv/pki/trust_bundle.pem]

  Without `--resource` the task takes every resource of the project's
  Ash domains that carries an MQTT declaration, which is also what
  `mix soot.contracts.build` puts into the contract bundle.

  Written to `--out` (default `priv/broker`):

    * `mosquitto.acl`: the ACL file (`AshMqtt.BrokerConfig.Mosquitto`).
    * `mosquitto.conf` (with `--identity certificate` only): the
      configuration that ACL needs, rendered from the bundled
      template. A TLS listener on 8883 for devices that requires a
      certificate from the PKI and takes the username from its common
      name, and a listener for the backend with a password file.
      `--ca-file` / `--cert-file` / `--key-file` point it at the
      material from `mix ash_pki.init`, `--acl-file` and
      `--password-file` at where the broker finds those two files
      (default: in `--out`). All paths are as the broker sees them.
    * `emqx_acl.conf`: EMQX authorization rules
      (`AshMqtt.BrokerConfig.EMQX`). Mount it as EMQX's `etc/acl.conf`
      or load it into a running broker with `mix soot.broker.push_emqx`.

  Both ACLs give a client only the topics the resources declare for
  its own tenant and device, and nothing else. `--backend-user`
  (repeatable) names a username that may use every topic; the
  backend's own MQTT connection needs one.

  ## `--identity`

  What the rules take as the device's identity
  (`AshMqtt.BrokerConfig`):

    * `certificate` (the default here): the device id is the common
      name of the client certificate, which is what enrollment issues
      (subject `/O=<tenant id>/CN=<device id>`).
      On **EMQX** the tenant is the username, and the broker has to be
      set up to ask the backend whether username and client id belong
      to the certificate: `mix ash_mqtt.gen.emqx_auth` /
      `mix ash_mqtt.push.emqx_auth` with the backend's `/broker/auth`.
      On **Mosquitto** the tenant cannot be bound: a device reaches
      the topics that carry its own device id, under any tenant
      segment. Declarations that depend on the tenant alone
      (`:tenant_isolated`) cannot be enforced there and make the task
      fail unless `--omit-unenforceable` leaves them out.
    * `credentials`: username is the tenant, client id the device, as
      the client states them. Only for brokers whose authentication
      vouches for both by other means; no `mosquitto.conf` is written.

  Pass `--mosquitto-only` or `--emqx-only` to render just one set.

  ## A directory to hand to Mosquitto

  A broker in a container reads its files from a directory of its own.
  `--broker-dir <dir>` names that directory as the broker sees it and
  makes it the default of the five path options: `<dir>/ca.pem`,
  `<dir>/server.pem`, `<dir>/server.key`, `<dir>/mosquitto.acl` and
  `<dir>/mosquitto.passwd`. `--server-cert` and `--server-key` (given
  together) copy the broker's certificate chain and key into `--out`
  as `server.pem` and `server.key`, and the CA certificates client
  certificates are verified against (`--ca`, default
  `priv/pki/trust_bundle.pem`) as `ca.pem`, and a `.gitignore` there
  keeps the key out of git. `--out` then holds everything the broker
  needs except the password file:

      mix soot.broker.gen_config --out priv/broker/mosquitto --mosquitto-only \\
          --backend-user backend --broker-dir /mosquitto/config/soot \\
          --backend-listener 1883 --persistence-dir /mosquitto/data \\
          --server-cert priv/pki/server_chain.pem --server-key priv/pki/server_key.pem
      docker cp priv/broker/mosquitto/. <container>:/mosquitto/config/soot
      docker exec <container> mosquitto_passwd -b -c \\
          /mosquitto/config/soot/mosquitto.passwd backend <password>

  The server certificate has to name the address devices connect to
  (`SOOT_BROKER_HOST`, which the contract bundle tells them).
  """

  use Mix.Task

  @switches [
    out: :string,
    resource: [:string, :keep],
    backend_user: [:string, :keep],
    identity: :string,
    omit_unenforceable: :boolean,
    mosquitto_only: :boolean,
    emqx_only: :boolean,
    mosquitto_template: :string,
    ca_file: :string,
    cert_file: :string,
    key_file: :string,
    acl_file: :string,
    password_file: :string,
    backend_listener: :string,
    persistence_dir: :string,
    broker_dir: :string,
    server_cert: :string,
    server_key: :string,
    ca: :string
  ]

  @impl Mix.Task
  def run(args) do
    # `loadpaths` + `compile` is enough to make operator resource
    # modules reachable for `Code.ensure_loaded/1`. Avoid `app.start`
    # — it boots the operator's full supervision tree (Bandit, repo,
    # …) just to render config files.
    Mix.Task.run("loadpaths")
    Mix.Task.run("compile")

    {opts, _} = OptionParser.parse!(args, strict: @switches)

    out = Keyword.get(opts, :out, "priv/broker")
    resources = resources(opts)

    only = mode(opts)
    identity = identity(opts)

    render_opts = [
      backend_users: Keyword.get_values(opts, :backend_user),
      identity: identity,
      unenforceable: if(opts[:omit_unenforceable], do: :omit, else: :raise)
    ]

    File.mkdir_p!(out)

    try do
      if only in [:both, :mosquitto], do: render_mosquitto(resources, out, render_opts, opts)
      if only in [:both, :emqx], do: render_emqx(resources, out, render_opts)
    rescue
      e in ArgumentError -> Mix.raise(Exception.message(e))
    end

    copy_broker_material(out, opts)
  end

  # The resources named with `--resource`, or else every resource of
  # the project's Ash domains that carries an MQTT declaration (what
  # `mix soot.contracts.build` bundles).
  defp resources(opts) do
    case Keyword.get_values(opts, :resource) do
      [] ->
        case discover_resources() do
          [] ->
            Mix.raise("""
            no resource with an MQTT declaration in the project's Ash domains \
            (config :#{Mix.Project.config()[:app]}, :ash_domains); name them with --resource <module>
            """)

          found ->
            Mix.shell().info("    resources: #{Enum.map_join(found, ", ", &inspect/1)}")
            found
        end

      names ->
        Enum.map(names, &load_module/1)
    end
  end

  defp discover_resources do
    app = Mix.Project.config()[:app]

    for domain <- Application.get_env(app, :ash_domains, []),
        resource <- Ash.Domain.Info.resources(domain),
        extensions = Spark.extensions(resource),
        AshMqtt.Resource in extensions or AshMqtt.Shadow in extensions,
        uniq: true,
        do: resource
  end

  # `--server-cert` / `--server-key`: the broker's certificate chain,
  # its key and the CA certificates, copied next to the rendered files.
  defp copy_broker_material(out, opts) do
    case {opts[:server_cert], opts[:server_key]} do
      {nil, nil} ->
        :ok

      {cert, key} when is_binary(cert) and is_binary(key) ->
        ca = Keyword.get(opts, :ca, "priv/pki/trust_bundle.pem")

        Enum.each(
          [{ca, "ca.pem"}, {cert, "server.pem"}, {key, "server.key"}],
          &copy_into(out, &1)
        )

        File.chmod!(Path.join(out, "server.key"), 0o600)
        ignore_secrets(out)

      _ ->
        Mix.raise("--server-cert and --server-key must be given together")
    end
  end

  defp copy_into(out, {source, name}) do
    if !File.regular?(source), do: Mix.raise("cannot read #{source}")
    target = Path.join(out, name)
    File.cp!(source, target)
    Mix.shell().info("    wrote #{target} (from #{source})")
  end

  # The key (and a password file kept next to it) stay out of git.
  defp ignore_secrets(out) do
    ignore = Path.join(out, ".gitignore")

    if !File.exists?(ignore) do
      File.write!(ignore, "server.key\nmosquitto.passwd\n")
      Mix.shell().info("    wrote #{ignore}")
    end

    :ok
  end

  defp identity(opts) do
    case Keyword.get(opts, :identity, "certificate") do
      "certificate" -> :certificate
      "credentials" -> :credentials
      other -> Mix.raise("--identity must be certificate or credentials, got: #{other}")
    end
  end

  defp mode(opts) do
    case {Keyword.get(opts, :mosquitto_only, false), Keyword.get(opts, :emqx_only, false)} do
      {true, true} -> Mix.raise("--mosquitto-only and --emqx-only are mutually exclusive")
      {true, _} -> :mosquitto
      {_, true} -> :emqx
      _ -> :both
    end
  end

  defp render_mosquitto(resources, out, render_opts, opts) do
    acl_path = Path.join(out, "mosquitto.acl")
    File.write!(acl_path, AshMqtt.BrokerConfig.Mosquitto.render(resources, render_opts))
    Mix.shell().info("    wrote #{acl_path}")

    if render_opts[:identity] == :certificate do
      {:ok, conf_path} = render_mosquitto_conf(out, acl_path, opts)
      Mix.shell().info("    wrote #{conf_path}")
    else
      Mix.shell().info(
        "    no mosquitto.conf: the bundled configuration is for --identity certificate"
      )
    end
  end

  defp render_mosquitto_conf(out, acl_path, opts) do
    {template_path, source} = resolve_template(opts)

    if !File.exists?(template_path) do
      Mix.raise(template_missing_message(template_path, source))
    end

    # Where the broker finds each file: in `--broker-dir` when given.
    in_broker = fn name, default ->
      case opts[:broker_dir] do
        nil -> default
        dir -> Path.join(dir, name)
      end
    end

    bindings = [
      ca_file: Keyword.get(opts, :ca_file, in_broker.("ca.pem", "priv/pki/trust_bundle.pem")),
      cert_file:
        Keyword.get(opts, :cert_file, in_broker.("server.pem", "priv/pki/server_chain.pem")),
      key_file: Keyword.get(opts, :key_file, in_broker.("server.key", "priv/pki/server_key.pem")),
      acl_file: Keyword.get(opts, :acl_file, in_broker.("mosquitto.acl", acl_path)),
      password_file:
        Keyword.get(
          opts,
          :password_file,
          in_broker.("mosquitto.passwd", Path.join(out, "mosquitto.passwd"))
        ),
      backend_listener: Keyword.get(opts, :backend_listener, "1883 127.0.0.1"),
      # Mosquitto wants the directory with its trailing slash.
      persistence_dir:
        String.trim_trailing(
          Keyword.get(opts, :persistence_dir, "priv/broker/mosquitto-data"),
          "/"
        ) <> "/"
    ]

    conf = EEx.eval_file(template_path, bindings)
    conf_path = Path.join(out, "mosquitto.conf")
    File.write!(conf_path, conf)
    {:ok, conf_path}
  end

  defp resolve_template(opts) do
    case Keyword.get(opts, :mosquitto_template) do
      nil ->
        bundled =
          :code.priv_dir(:soot)
          |> List.to_string()
          |> Path.join("templates/mosquitto.conf.eex")

        {bundled, :bundled}

      explicit ->
        {explicit, :explicit}
    end
  end

  defp template_missing_message(path, :explicit) do
    "mosquitto template not found at `#{path}` (passed via --mosquitto-template)"
  end

  defp template_missing_message(path, :bundled) do
    "bundled mosquitto template missing at `#{path}` — this should not happen; please file a bug"
  end

  defp render_emqx(resources, out, render_opts) do
    acl_path = Path.join(out, "emqx_acl.conf")
    emqx_opts = Keyword.take(render_opts, [:backend_users, :identity])
    File.write!(acl_path, AshMqtt.BrokerConfig.EMQX.render(resources, emqx_opts))
    Mix.shell().info("    wrote #{acl_path}")
  end

  defp load_module(name) do
    mod = Module.concat([name])

    case Code.ensure_loaded(mod) do
      {:module, ^mod} ->
        mod

      {:error, :nofile} ->
        Mix.raise("""
        could not load resource module `#{inspect(mod)}` — make sure it's
        compiled and reachable from this project (did you forget
        `MIX_ENV=test`?)
        """)

      {:error, reason} ->
        Mix.raise("could not load resource module `#{inspect(mod)}`: #{inspect(reason)}")
    end
  end
end
