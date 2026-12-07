defmodule Mix.Tasks.Soot.Broker.PushEmqx do
  @shortdoc "Loads the rendered EMQX authorization rules into a running broker"

  @moduledoc """
  Loads the `emqx_acl.conf` rendered by `mix soot.broker.gen_config`
  into a running EMQX 5.x / 6.x over its REST API.

      mix soot.broker.push_emqx \\
          --url http://localhost:18083 \\
          --api-key $EMQX_API_KEY \\
          --api-secret $EMQX_API_SECRET \\
          [--in priv/broker/emqx_acl.conf] \\
          [--dry-run]

  The push itself is `AshMqtt.BrokerConfig.EMQX.Api.push/2`: the rules
  replace the content of the broker's `file` authorization source in
  one request (`PUT /api/v5/authorization/sources/file`, or a `POST`
  that creates the source when the broker has none), and EMQX
  distributes them to the cluster. This task only adds the defaults
  that match `mix soot.broker.gen_config --out priv/broker`.

  The rules end in a deny-all, but EMQX consults its authorization
  sources in order: remove or reorder any source that sits before
  `file`, and set `authorization.no_match = deny` if you render without
  the closing rule.

  ## Configuration

  Arguments win over the environment variables `EMQX_API_URL`,
  `EMQX_API_KEY` and `EMQX_API_SECRET`. The URL defaults to
  `http://localhost:18083`, `--in` to `priv/broker/emqx_acl.conf`.
  `--dry-run` prints what would be sent without contacting the broker.
  The task exits non-zero with the broker's answer when the push fails.
  """

  use Mix.Task

  alias AshMqtt.BrokerConfig.EMQX.Api

  @switches [url: :string, api_key: :string, api_secret: :string, in: :string, dry_run: :boolean]
  @aliases [u: :url, k: :api_key, s: :api_secret, i: :in]

  @default_in "priv/broker/emqx_acl.conf"

  @impl Mix.Task
  def run(argv) do
    {opts, _} = OptionParser.parse!(argv, strict: @switches, aliases: @aliases)

    path = opts[:in] || @default_in
    url = opts[:url] || System.get_env("EMQX_API_URL") || "http://localhost:18083"
    acl_conf = read_rules!(path)

    if opts[:dry_run] do
      request = Api.update_request(acl_conf)

      Mix.shell().info("""
      DRY RUN, would send to #{url}:
        #{String.upcase(to_string(request.method))} #{request.path}
        (POST #{Api.create_request(acl_conf).path} if the broker has no file source)
        rules: #{path} (#{byte_size(acl_conf)} bytes)
      """)
    else
      push!(acl_conf, path, url, opts)
    end
  end

  defp read_rules!(path) do
    case File.read(path) do
      {:ok, body} ->
        body

      {:error, reason} ->
        Mix.raise("""
        Cannot read #{path} (#{:file.format_error(reason)}).

        Render it with `mix soot.broker.gen_config --out priv/broker --resource …`,
        or pass `--in <path>`.
        """)
    end
  end

  defp push!(acl_conf, path, url, opts) do
    push_opts = [
      url: url,
      api_key: credential!(opts, :api_key, "EMQX_API_KEY", "--api-key"),
      api_secret: credential!(opts, :api_secret, "EMQX_API_SECRET", "--api-secret")
    ]

    case Api.push(acl_conf, push_opts) do
      {:ok, outcome} ->
        Mix.shell().info("==> Pushed #{path} to #{url} (file authorization source #{outcome})")

      {:error, {:http_error, status, body}} ->
        Mix.raise("EMQX rejected #{path} (status #{status}): #{body}")

      {:error, {:transport_error, reason}} ->
        Mix.raise("Could not reach EMQX at #{url}: #{inspect(reason)}")
    end
  end

  defp credential!(opts, key, env, flag) do
    opts[key] || System.get_env(env) || Mix.raise("missing #{flag} (or #{env} env)")
  end
end
