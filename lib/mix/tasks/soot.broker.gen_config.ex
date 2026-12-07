defmodule Mix.Tasks.Soot.Broker.GenConfig do
  @shortdoc "Render Mosquitto and EMQX ACLs from MQTT-using resources"

  @moduledoc """
  Runs `ash_mqtt`'s broker config generators for Mosquitto and EMQX in
  one command.

      mix soot.broker.gen_config \\
            --out priv/broker \\
            --resource MyApp.Devices.DeviceShadow \\
            [--backend-user backend] \\
            [--mosquitto-only | --emqx-only] \\
            [--mosquitto-template priv/templates/mosquitto.conf.eex \\
             --ca-file priv/pki/trust_bundle.pem \\
             --cert-file priv/pki/server_chain.pem \\
             --key-file priv/pki/server_key.pem]

  Written to `--out`:

    * `mosquitto.acl`: the ACL file (`AshMqtt.BrokerConfig.Mosquitto`).
    * `mosquitto.conf`: a listener config rendered from the bundled
      template: TLS on 8883 that requires a client certificate from
      the PKI, and the ACL file above. `--ca-file` / `--cert-file` /
      `--key-file` point it at the material from `mix ash_pki.init`.
    * `emqx_acl.conf`: EMQX authorization rules
      (`AshMqtt.BrokerConfig.EMQX`). Mount it as EMQX's `etc/acl.conf`
      or load it into a running broker with `mix soot.broker.push_emqx`.

  Both ACLs give a client only the topics the resources declare, bound
  to its own username (tenant) and client id (device), and nothing
  else. Whether a client can claim somebody else's is up to the
  broker's authentication: see "MQTT identity" in the `soot_core`
  README (EMQX can bind them to the certificate; Mosquitto cannot). `--backend-user` (repeatable) names a username that may use
  every topic; the backend's own MQTT connection needs one.

  Pass `--mosquitto-only` or `--emqx-only` to render just one set.
  """

  use Mix.Task

  @switches [
    out: :string,
    resource: [:string, :keep],
    backend_user: [:string, :keep],
    mosquitto_only: :boolean,
    emqx_only: :boolean,
    mosquitto_template: :string,
    ca_file: :string,
    cert_file: :string,
    key_file: :string,
    persistence_dir: :string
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

    out = Keyword.fetch!(opts, :out)
    resources = opts |> Keyword.get_values(:resource) |> Enum.map(&load_module/1)

    if resources == [] do
      Mix.raise("at least one --resource <module> is required")
    end

    only = mode(opts)
    render_opts = [backend_users: Keyword.get_values(opts, :backend_user)]

    File.mkdir_p!(out)

    if only in [:both, :mosquitto], do: render_mosquitto(resources, out, render_opts, opts)
    if only in [:both, :emqx], do: render_emqx(resources, out, render_opts)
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

    {:ok, conf_path} = render_mosquitto_conf(out, acl_path, opts)
    Mix.shell().info("    wrote #{conf_path}")
  end

  defp render_mosquitto_conf(out, acl_path, opts) do
    {template_path, source} = resolve_template(opts)

    if !File.exists?(template_path) do
      Mix.raise(template_missing_message(template_path, source))
    end

    bindings = [
      ca_file: Keyword.get(opts, :ca_file, "priv/pki/trust_bundle.pem"),
      cert_file: Keyword.get(opts, :cert_file, "priv/pki/server_chain.pem"),
      key_file: Keyword.get(opts, :key_file, "priv/pki/server_key.pem"),
      acl_file: acl_path,
      persistence_dir: Keyword.get(opts, :persistence_dir, "priv/broker/mosquitto-data")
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
    File.write!(acl_path, AshMqtt.BrokerConfig.EMQX.render(resources, render_opts))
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
