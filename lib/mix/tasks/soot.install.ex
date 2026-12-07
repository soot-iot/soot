defmodule Mix.Tasks.Soot.Install.Docs do
  @moduledoc false

  def short_doc do
    "Installs the Soot IoT framework into a Phoenix project"
  end

  def example do
    "mix igniter.install soot"
  end

  def long_doc do
    """
    #{short_doc()}

    Composes every per-library installer in dependency order and adds
    what belongs to none of them. See `docs/UI-SPEC.md` in the `soot`
    repository for the design.

    ## Bootstrap from a clean machine

    ```bash
    mix archive.install hex igniter_new
    mix archive.install hex phx_new
    mix igniter.new my_iot --with phx.new \\
        --install gettext@1.0.2,soot@github:soot-iot/soot --yes
    cd my_iot
    mix ash.setup                      # create the database, run migrations
    mix ash_pki.init --out priv/pki    # CA hierarchy + server certificate
    mix soot.seed --demo               # tenant, admin user, demo devices
    mix phx.server
    ```

    `gettext@1.0.2` is there because `cinder` (the admin tables)
    requires `gettext ~> 1.0.0` while `phx.new` locks 1.1; the pin has
    to be on the command line because dependency resolution fails
    before this installer is fetched. The README in the `soot`
    repository continues from here (ClickHouse tables, contract bundle,
    broker ACL).

    ## What it adds on top of the composed installers

    Each composed installer generates its own resources, domain and
    routes. This task adds:

      * With `--example`, `<App>.Devices.DeviceShadow`, an example
        MQTT shadow resource.
      * `<App>.DeviceListener`: an HTTPS listener (default port 4443)
        on the same endpoint that asks for a client certificate,
        started once `priv/pki/server_chain.pem` exists. The device
        endpoints (`/enroll`, `/ingest`, `/.well-known/soot/contract`)
        only answer there.
      * `config/runtime.exs`: broker, ClickHouse and device-listener
        settings read from the environment.
      * On the generated `User`: `:role`, `:tenant_id`, an
        admin-provisioning action, and public registration disabled.

    ## Example

    ```bash
    #{example()}
    ```

    ## Options

    * `--example` / `--no-example` — when set (default: ON), each
      child installer runs with `--example` so the generated project
      is populated with illustrative resources (outdoor temperature
      stream, weather shadow). Pass `--no-example` for a clean
      skeleton. Only the Soot libraries' installers receive the flag.
    * `--auth-strategy <strategy>` — strategy passed through to
      `ash_authentication.install` so the generated `User` resource
      ships with a working auth flow. Defaults to `magic_link`,
      which pairs with the dev Swoosh mailer for a zero-config
      sign-in. Use `password` (or any other strategy
      `ash_authentication.install` accepts) to override.
    * `--yes` — answer "yes" to dependency-fetching prompts
      (passed through to child installers).
    """
  end
end

if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.Soot.Install do
    @shortdoc "#{__MODULE__.Docs.short_doc()}"
    @moduledoc __MODULE__.Docs.long_doc()

    use Igniter.Mix.Task

    # The order matters: each child relies on resources / config the
    # earlier ones produced.
    @child_installers [
      "ash.install",
      "ash_postgres.install",
      "ash_phoenix.install",
      "ash_authentication.install",
      "ash_authentication_phoenix.install",
      "cinder.install",
      "ash_pki.install",
      "soot_core.install",
      "ash_mqtt.install",
      "soot_telemetry.install",
      "soot_segments.install",
      "soot_contracts.install",
      "soot_admin.install"
    ]

    @default_auth_strategy "magic_link"

    # `:ash_postgres` is an *optional* dep of `:ash_authentication`, so
    # mix won't pull it transitively even though `soot_core.install`
    # generates `AshPostgres.DataLayer`-backed resources. Declaring it
    # here adds it to the consumer's `mix.exs` (and runs `mix deps.get`)
    # before `soot.install`'s compose chain reaches `ash_postgres.install`,
    # so the task is loadable when we go to compose it.
    @forced_top_level_deps [{:ash_postgres, "~> 2.6"}]

    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{
        group: :soot,
        example: __MODULE__.Docs.example(),
        only: nil,
        composes: @child_installers,
        installs: @forced_top_level_deps,
        schema: [
          example: :boolean,
          yes: :boolean,
          auth_strategy: :string
        ],
        defaults: [example: true, yes: false, auth_strategy: @default_auth_strategy],
        aliases: [y: :yes, e: :example]
      }
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      options = igniter.args.options

      igniter
      |> include_existing_marker_files()
      |> compose_children(igniter.args.argv, options)
      |> ensure_citext_extension()
      |> generate_example_shadow(options)
      |> patch_broker_runtime_config()
      |> patch_clickhouse_runtime_config()
      |> add_device_listener()
      |> patch_user_resource()
      |> patch_router_disable_registration()
      |> note_next_steps(options)
    end

    # `ash_authentication.install` generates a `User` resource with a
    # `:ci_string` email attribute. AshPostgres maps `:ci_string` to
    # the `:citext` Postgres column type, so the generated migration
    # creates `users.email` as `:citext`. The extension itself is only
    # installed if `"citext"` is present in the consumer Repo's
    # `installed_extensions/0` callback.
    #
    # `ash_authentication.install` itself calls
    # `AshPostgres.Igniter.add_postgres_extension(repo, "citext")` in
    # its `setup_data_layer/2` step, and as long as ash_postgres.install
    # has run first the addition lands correctly. The
    # `child_already_installed?` clause for `ash_postgres.install`
    # above is what keeps that ordering honest on a fresh `phx.new`
    # project (where `Repo` exists as an `Ecto.Repo` but has no
    # `installed_extensions/0`).
    #
    # Add it explicitly here as belt-and-braces, in case anything
    # upstream regresses: locate the consumer Repo and append
    # `"citext"` to `installed_extensions/0` if not already there.
    # `add_postgres_extension/3` is idempotent (it uses
    # `Igniter.Code.List.append_new_to_list/2`), so running this
    # after `ash_authentication.install`'s own attempt is safe.
    defp ensure_citext_extension(igniter) do
      if Code.ensure_loaded?(AshPostgres.Igniter) do
        case AshPostgres.Igniter.list_repos(igniter) do
          {igniter, [repo | _]} ->
            AshPostgres.Igniter.add_postgres_extension(igniter, repo, "citext")

          {igniter, []} ->
            igniter
        end
      else
        igniter
      end
    end

    # `phx.new --database postgres` creates `lib/<app>/repo.ex` before
    # any installer runs. When `ash_postgres.install` is then composed,
    # it goes through `Igniter.Project.Module.find_and_update_or_create_module/4`,
    # which discovers tracked files but trips on untracked-on-disk
    # files with a "File already exists" error. Pre-include the
    # conventional path for every marker module here so the composed
    # installs follow the *update* branch and patch the existing file
    # instead of trying to recreate it.
    defp include_existing_marker_files(igniter) do
      Enum.reduce(@child_installers, igniter, &include_marker_if_present/2)
    end

    defp include_marker_if_present(task, igniter) do
      case child_marker_module(task) do
        nil -> igniter
        {kind, suffix} -> include_module_file(igniter, kind, suffix)
      end
    end

    defp include_module_file(igniter, kind, suffix) do
      module =
        case kind do
          :app -> Igniter.Project.Module.module_name(igniter, suffix)
          :web -> Igniter.Libs.Phoenix.web_module_name(igniter, suffix)
        end

      path = Igniter.Project.Module.proper_location(igniter, module)

      if File.exists?(path) do
        Igniter.include_existing_file(igniter, path)
      else
        igniter
      end
    end

    # What each child is run with:
    #
    #   * `--example` only reaches the Soot libraries. `ash.install
    #     --example` would plant Ash's helpdesk demo in the project.
    #   * `--auth-strategy` only reaches the two authentication
    #     installers. It defaults to `magic_link`: without a strategy
    #     `ash_authentication.install` generates a `User` with no
    #     `strategies` block and sign-in has nothing to work with.
    #   * everything else the operator typed (`--yes`, ...) reaches
    #     every child.
    @example_children ~w(ash_pki.install soot_core.install ash_mqtt.install
                         soot_telemetry.install soot_segments.install
                         soot_contracts.install soot_admin.install)
    @auth_children ~w(ash_authentication.install ash_authentication_phoenix.install)

    @doc false
    def child_argv(task, argv, options) do
      argv
      |> strip_flags(["--example", "--no-example", "-e"])
      |> strip_option("--auth-strategy")
      |> maybe_append(task in @example_children and options[:example] == true, ["--example"])
      |> maybe_append(
        task in @auth_children and is_binary(options[:auth_strategy]),
        ["--auth-strategy", to_string(options[:auth_strategy])]
      )
    end

    defp strip_flags(argv, flags), do: Enum.reject(argv, &(&1 in flags))

    defp strip_option(argv, name) do
      case Enum.split_while(argv, &(&1 != name)) do
        {before, [^name, _value | rest]} -> before ++ rest
        {before, [^name]} -> before
        {before, []} -> Enum.reject(before, &String.starts_with?(&1, name <> "="))
      end
    end

    defp maybe_append(argv, true, extra), do: argv ++ extra
    defp maybe_append(argv, false, _extra), do: argv

    # `ash_authentication.install` and friends call
    # `Igniter.apply_and_fetch_dependencies/2` deep in their chain
    # (via `Ash.Policy.Authorizer.install/5`), which is unavailable
    # under `Igniter.Test.test_project/1`. The other composed children
    # behave fine in test_mode and produce the formatter `import_deps`
    # / scope edits soot's own tests assert on, so we keep running
    # them. The skipped installers have their own test suites in their
    # own repos.
    @test_mode_skip ~w(ash_authentication.install ash_authentication_phoenix.install)

    defp compose_children(igniter, argv, options) do
      Enum.reduce(@child_installers, igniter, fn task, igniter ->
        cond do
          igniter.assigns[:test_mode?] == true and task in @test_mode_skip ->
            Igniter.add_warning(igniter, """
            Skipping `mix #{task}` — running under Igniter's test_mode.

            This installer ultimately calls
            `Igniter.apply_and_fetch_dependencies/2`, which is not
            available under `Igniter.Test.test_project/1`. Test it in
            its own repo's suite.
            """)

          not task_available?(task) ->
            Igniter.add_warning(igniter, """
            Skipping `mix #{task}` — the task is not available.

            This usually means the corresponding library has not yet
            published an installer. Re-run `mix igniter.install soot`
            once the library is updated, or run the installer manually.
            """)

          child_already_installed?(igniter, task) ->
            Igniter.add_notice(igniter, """
            Skipping `mix #{task}` — already installed (marker module
            present). Re-run that installer directly if you need to
            re-apply it.
            """)

          true ->
            Igniter.compose_task(igniter, task, child_argv(task, argv, options))
        end
      end)
    end

    defp task_available?(task) do
      Mix.Task.get(task) != nil
    end

    # Each child installer leaves at least one operator-namespaced
    # module in `lib/`. If we see the marker module, the child has
    # already been run (probably via `mix igniter.new --install <child>`)
    # and re-composing it here would explode on "File already exists".
    #
    # `:app` markers live under the operator's app namespace
    # (e.g. `Backend.Accounts.User`); `:web` markers live under the
    # operator's web namespace (e.g. `BackendWeb.AuthController`).
    #
    # `ash_postgres.install`'s marker is `Repo` for the
    # *pre-inclusion* step (`include_existing_marker_files`) — that
    # path needs to load `lib/<app>/repo.ex` from disk so the
    # composed `ash_postgres.install` finds an existing module to
    # update rather than tripping on "File already exists". The
    # *skip-if-already-installed* check below explicitly excludes
    # `ash_postgres.install`, because `phx.new` always generates the
    # Repo module (as an `Ecto.Repo`) on a fresh project — a naive
    # marker check would false-positive on every install and skip
    # ash_postgres.install entirely, leaving the Repo unconverted
    # and missing `installed_extensions/0`. Downstream that breaks
    # `ash_authentication.install`'s citext addition (it falls back
    # to creating a brand-new `installed_extensions/0` returning just
    # `["citext"]`, since the function ash_postgres.install would
    # have added isn't there). ash_postgres.install is idempotent
    # (it no-ops when the Repo is already an `AshPostgres.Repo`), so
    # always running it is safe.
    defp child_already_installed?(_igniter, "ash_postgres.install"), do: false

    defp child_already_installed?(igniter, task) do
      case child_marker_module(task) do
        nil ->
          false

        {:app, suffix} ->
          module = Igniter.Project.Module.module_name(igniter, suffix)
          {exists?, _igniter} = Igniter.Project.Module.module_exists(igniter, module)
          exists?

        {:web, suffix} ->
          module = Igniter.Libs.Phoenix.web_module_name(igniter, suffix)
          {exists?, _igniter} = Igniter.Project.Module.module_exists(igniter, module)
          exists?
      end
    end

    # Only installers that are not safe to run twice have a marker.
    # The Soot libraries' installers check for their own modules and
    # are simply composed again.
    @child_markers %{
      "ash_authentication.install" => {:app, "Accounts.User"},
      "ash_authentication_phoenix.install" => {:web, "AuthController"},
      "ash_postgres.install" => {:app, "Repo"},
      "soot_admin.install" => {:web, "AdminLayouts"}
    }

    defp child_marker_module(task), do: Map.get(@child_markers, task)

    # When `--example` is set, generate the example device shadow
    # resource in the operator's project. Demonstrates the three
    # shadow patterns — boolean toggle, integer tunable, free-form
    # label — that the device-side example consumes.
    #
    # `AshMqtt.Shadow` is an `Ash.Resource` extension; the shadow
    # declaration lives on a resource that owns the shadow attributes.
    defp generate_example_shadow(igniter, options) do
      if options[:example] do
        web_app = Igniter.Project.Application.app_name(igniter)
        module = Igniter.Project.Module.module_name(igniter, "Devices.DeviceShadow")

        {exists?, igniter} = Igniter.Project.Module.module_exists(igniter, module)

        if exists? do
          igniter
        else
          Igniter.Project.Module.create_module(
            igniter,
            module,
            ~s'''
            @moduledoc """
            Per-device shadow resource demonstrating three shadow
            patterns:

              * `:weather_enabled` — boolean toggle (binary control)
              * `:weather_interval_s` — integer tunable (numeric setting)
              * `:label` — free-form string (operator-set metadata)

            Generated by `mix soot.install --example`. Operators own
            this file post-install; the framework does not re-touch it.

            Declared under `SootCore.Domain` (the registered framework
            domain) with `validate_domain_inclusion?: false` because
            the resource is operator-owned, not part of `SootCore.Domain`'s
            `resources` block. Move it under your own domain by
            replacing the `domain:` option once you have one.

            See `SootCore.DeviceShadow` for the durable backing store
            (desired/reported maps, version, last_reported_at).
            """

            use Ash.Resource,
              otp_app: :#{web_app},
              domain: SootCore.Domain,
              validate_domain_inclusion?: false,
              data_layer: Ash.DataLayer.Ets,
              extensions: [AshMqtt.Shadow]

            attributes do
              uuid_primary_key :id

              attribute :weather_enabled, :boolean,
                default: true,
                public?: true,
                description: "If false, device pauses outdoor_temperature publishing."
              attribute :weather_interval_s, :integer,
                default: 60,
                public?: true,
                description: "Seconds between outdoor_temperature samples."
              attribute :label, :string,
                public?: true,
                description: "Free-form operator-set label. Echoed in reported state."
              attribute :firmware_version, :string, public?: true
              attribute :uptime_s, :integer, public?: true
            end

            actions do
              defaults [:read, :destroy, :create, :update]
            end

            mqtt_shadow do
              base "tenants/:tenant_id/devices/:device_id/shadow"
              as :device_shadow
              qos 1
              retain true
              payload_format :json
              acl :device_owned

              desired_attributes [:weather_enabled, :weather_interval_s, :label]
              reported_attributes [
                :weather_enabled,
                :weather_interval_s,
                :label,
                :firmware_version,
                :uptime_s
              ]
            end
            '''
          )
        end
      else
        igniter
      end
    end

    # Broker connection settings in `config/runtime.exs`, read from the
    # environment so one release works in every environment. The
    # defaults are the files `mix ash_pki.init --out priv/pki` writes
    # and a broker with a TLS listener on localhost:8883.
    defp patch_broker_runtime_config(igniter) do
      igniter
      |> set_runtime_env(:ash_mqtt, [:broker_url], "ssl://localhost:8883", "SOOT_BROKER_URL")
      |> set_runtime_env(:ash_mqtt, [:ca_path], "priv/pki/trust_bundle.pem", "SOOT_BROKER_CA")
      |> set_runtime_env(
        :ash_mqtt,
        [:cert_path],
        "priv/pki/server_chain.pem",
        "SOOT_BROKER_CERT"
      )
      |> set_runtime_env(:ash_mqtt, [:key_path], "priv/pki/server_key.pem", "SOOT_BROKER_KEY")
    end

    # ClickHouse connection settings in `config/runtime.exs`:
    # `:clickhouse_url` plus the database and credentials
    # `SootTelemetry.Writer.ClickHouse` (and `mix soot_telemetry.migrate`)
    # connect with.
    defp patch_clickhouse_runtime_config(igniter) do
      igniter
      |> set_runtime_env(
        :soot_telemetry,
        [:clickhouse_url],
        "http://localhost:8123",
        "SOOT_CH_URL"
      )
      |> set_runtime_env(
        :soot_telemetry,
        [SootTelemetry.Writer.ClickHouse, :database],
        "default",
        "SOOT_CH_DATABASE"
      )
      |> set_runtime_env(
        :soot_telemetry,
        [SootTelemetry.Writer.ClickHouse, :username],
        "default",
        "SOOT_CH_USER"
      )
      |> set_runtime_env(
        :soot_telemetry,
        [SootTelemetry.Writer.ClickHouse, :password],
        "",
        "SOOT_CH_PASSWORD"
      )
    end

    # The device endpoints sit behind `AshPki.Plug.MTLS`, which reads
    # the client certificate from the TLS handshake, so they need a
    # listener that terminates TLS and asks for one. `phx.new` only
    # configures plain HTTP.
    #
    # The listener is a second Bandit serving the same endpoint, started
    # from the supervision tree, rather than the endpoint's own `https:`
    # option: with that set, Phoenix builds every URL it generates (the
    # magic-link email, for one) for the HTTPS listener, whose
    # certificate comes from the device PKI and is not one a browser
    # trusts. It is only configured once the server certificate exists,
    # so the app still boots before `mix ash_pki.init` has run.
    defp add_device_listener(igniter) do
      app = Igniter.Project.Application.app_name(igniter)
      {igniter, endpoint} = endpoint_module(igniter)
      listener = Igniter.Project.Module.module_name(igniter, "DeviceListener")
      {exists?, igniter} = Igniter.Project.Module.module_exists(igniter, listener)

      if exists? do
        igniter
      else
        igniter
        |> Igniter.Project.Module.create_module(listener, """
        @moduledoc \"\"\"
        HTTPS listener for devices: serves `#{inspect(endpoint)}` over TLS
        and asks the client for a certificate, which is what
        `AshPki.Plug.MTLS` on the device routes (`/enroll`, `/ingest`,
        `/.well-known/soot/contract`) checks. A client without a
        certificate can connect; those routes then answer `403`.

        Configured in `config/runtime.exs` under
        `config :#{app}, #{inspect(listener)}` (any `Bandit` option), from
        `SOOT_DEVICE_PORT`, `SOOT_TLS_CERT`, `SOOT_TLS_KEY` and
        `SOOT_TLS_CA`. Without that configuration, which is the case
        until `mix ash_pki.init` has written the server certificate,
        nothing is started. Like the endpoint itself it only listens
        when the endpoint serves (`mix phx.server`, or `server: true`
        in its configuration), not for every mix task that boots the
        application.

        If TLS is terminated by a proxy instead, remove this from the
        supervision tree and see `AshPki.Plug.MTLS` for `:header_mode`.

        Generated by `mix soot.install`. You own this file.
        \"\"\"

        def child_spec(_opts) do
          opts = Application.get_env(:#{app}, __MODULE__)

          if opts && serving?() do
            [plug: #{inspect(endpoint)}, scheme: :https]
            |> Keyword.merge(opts)
            |> Bandit.child_spec()
            |> Map.put(:id, __MODULE__)
          else
            %{id: __MODULE__, start: {__MODULE__, :not_started, []}, restart: :temporary}
          end
        end

        @doc false
        def not_started, do: :ignore

        # The same condition Phoenix uses to decide whether an endpoint
        # starts its listeners.
        defp serving? do
          Application.get_env(:phoenix, :serve_endpoints, false) or
            Keyword.get(Application.get_env(:#{app}, #{inspect(endpoint)}, []), :server, false)
        end
        """)
        |> Igniter.Project.Application.add_new_child(listener, after: [endpoint])
        |> device_listener_runtime_config(app, listener)
      end
    end

    defp device_listener_runtime_config(igniter, app, listener) do
      code = """
      # Device-facing HTTPS listener (mutual TLS). Added by `mix soot.install`.
      # Relative paths are taken from the directory the app is started in.
      soot_tls_cert = Path.expand(System.get_env("SOOT_TLS_CERT", "priv/pki/server_chain.pem"))
      soot_tls_key = Path.expand(System.get_env("SOOT_TLS_KEY", "priv/pki/server_key.pem"))
      soot_tls_ca = Path.expand(System.get_env("SOOT_TLS_CA", "priv/pki/trust_bundle.pem"))

      if File.exists?(soot_tls_cert) and File.exists?(soot_tls_key) and File.exists?(soot_tls_ca) do
        config :#{app}, #{inspect(listener)},
          port: String.to_integer(System.get_env("SOOT_DEVICE_PORT", "4443")),
          certfile: soot_tls_cert,
          keyfile: soot_tls_key,
          thousand_island_options: [
            transport_options: [
              cacertfile: soot_tls_ca,
              verify: :verify_peer,
              fail_if_no_peer_cert: false
            ]
          ]
      end
      """

      Igniter.update_elixir_file(igniter, "config/runtime.exs", fn zipper ->
        if zipper |> Sourceror.Zipper.topmost_root() |> Macro.to_string() =~ "SOOT_DEVICE_PORT" do
          {:ok, zipper}
        else
          {:ok, Igniter.Code.Common.add_code(zipper, code)}
        end
      end)
    end

    defp endpoint_module(igniter) do
      {igniter, router} = Igniter.Libs.Phoenix.select_router(igniter)

      case router && Igniter.Libs.Phoenix.endpoints_for_router(igniter, router) do
        {igniter, [endpoint | _]} -> {igniter, endpoint}
        _ -> {igniter, Igniter.Libs.Phoenix.web_module_name(igniter, "Endpoint")}
      end
    end

    defp set_runtime_env(igniter, app, key_path, default, env_var) do
      Igniter.Project.Config.configure(
        igniter,
        "runtime.exs",
        app,
        key_path,
        {:code, Sourceror.parse_string!(~s|System.get_env("#{env_var}", "#{default}")|)}
      )
    end

    # Adds `:role` (default `:admin`) and `:tenant_id` to the User
    # resource generated by `ash_authentication.install`, an
    # internal `:register_admin` create action gated by a policy that
    # accepts `:seed` System actors or existing `:admin` users, and
    # flips the magic-link strategy's `registration_enabled?` to
    # `false`. Together these turn the User into an admin-only actor
    # whose tenant scope is read by the per-resource policies in
    # soot_core / ash_pki / soot_telemetry / soot_segments /
    # soot_contracts. Public sign-up is closed; admin provisioning
    # routes through `mix soot.seed` (System `:seed` actor) or an
    # existing admin onboarding a peer.
    defp patch_user_resource(igniter) do
      user_module = Igniter.Project.Module.module_name(igniter, "Accounts.User")
      {exists?, igniter} = Igniter.Project.Module.module_exists(igniter, user_module)

      if exists? do
        igniter
        |> Ash.Resource.Igniter.add_new_attribute(user_module, :role, """
        attribute :role, :atom do
          default :admin
          allow_nil? false
          public? true
          constraints one_of: [:admin]
        end
        """)
        |> Ash.Resource.Igniter.add_new_attribute(user_module, :tenant_id, """
        attribute :tenant_id, :uuid do
          public? true
        end
        """)
        |> Ash.Resource.Igniter.add_new_action(user_module, :register_admin, """
        create :register_admin do
          description \"\"\"
          Magic-link admin provisioning. The user authenticates via
          the existing magic-link flow once their row exists; this
          action only creates the row. Restricted to the `:seed`
          System actor or an existing `:admin` user (see policy on
          this action) so disabling public registration on the
          magic-link strategy doesn't block legitimate operator
          onboarding (`mix soot.seed`, ops scripts, admin-onboards-
          admin flows).

          Uses arguments + `change set_attribute(...)` (the same
          pattern as `:sign_in_with_magic_link`) instead of `accept`
          because Spark's compile-time `accept` validator runs
          before AshAuthentication's `:email` attribute is observable
          in this resource module's DSL state.
          \"\"\"

          argument :email, :ci_string, allow_nil?: false
          argument :tenant_id, :uuid, allow_nil?: false

          change set_attribute(:email, arg(:email))
          change set_attribute(:role, :admin)
          change set_attribute(:tenant_id, arg(:tenant_id))

          upsert? true
          upsert_identity :unique_email
        end
        """)
        |> Ash.Resource.Igniter.add_policy(
          user_module,
          quote(do: action(:register_admin)),
          quote do
            authorize_if(actor_attribute_equals(:part, :seed))
            authorize_if(actor_attribute_equals(:role, :admin))
          end
        )
        |> disable_registration_in_user(user_module)
      else
        igniter
      end
    end

    defp disable_registration_in_user(igniter, user_module) do
      path = Igniter.Project.Module.proper_location(igniter, user_module)

      if Igniter.exists?(igniter, path) do
        Igniter.update_file(igniter, path, fn source ->
          content = Rewrite.Source.get(source, :content)

          updated =
            content
            |> String.replace("registration_enabled? true", "registration_enabled? false")
            |> rewrite_sign_in_with_magic_link()

          Rewrite.Source.update(source, :content, updated)
        end)
      else
        igniter
      end
    end

    # With `registration_enabled? false`, AshAuthentication's verifier
    # requires `:sign_in_with_magic_link` to be a `:read` action; the
    # generated one is the upsert-on-sign-in `:create`. Swap the whole
    # `create :sign_in_with_magic_link do ... end` block for the read
    # form the verifier asks for. The block is found by its opening
    # line and the `end` at the same indentation, so it does not
    # depend on what ash_authentication's generator puts inside it.
    @sign_in_create_block ~r/^([ \t]*)create :sign_in_with_magic_link do\n.*?\n\1end$/ms

    @sign_in_read_block """
    read :sign_in_with_magic_link do
      description "Sign in a user with magic link."

      argument :token, :string do
        description "The token from the magic link that was sent to the user"
        allow_nil? false
        sensitive? true
      end

      # Uses the information from the token to sign in the user
      prepare AshAuthentication.Strategy.MagicLink.SignInPreparation

      metadata :token, :string do
        allow_nil? false
      end
    end\
    """

    @doc false
    def rewrite_sign_in_with_magic_link(content) do
      Regex.replace(@sign_in_create_block, content, fn _whole, indent ->
        @sign_in_read_block
        |> String.split("\n")
        |> Enum.map_join("\n", fn
          "" -> ""
          line -> indent <> line
        end)
      end)
    end

    # Removes the `register_path:` option from the `sign_in_route(...)`
    # call in the operator's router. With registration disabled on
    # the magic-link strategy, the registration UI route would 404 on
    # POST anyway; clearing the option avoids the dead-link surface
    # in the sign-in template.
    defp patch_router_disable_registration(igniter) do
      {igniter, router} = Igniter.Libs.Phoenix.select_router(igniter)
      maybe_drop_register_path(igniter, router)
    end

    defp maybe_drop_register_path(igniter, nil), do: igniter

    defp maybe_drop_register_path(igniter, router) do
      path = Igniter.Project.Module.proper_location(igniter, router)

      if Igniter.exists?(igniter, path),
        do: Igniter.update_file(igniter, path, &drop_register_path/1),
        else: igniter
    end

    # Removes a `register_path: "..."` keyword from `sign_in_route`.
    # Matches the kwarg + trailing comma + the whitespace/newline that
    # would otherwise leave the next line with its indent intact, so
    # the result is the same shape with the next kwarg taking its
    # place. Only matches when register_path is followed by another
    # kwarg (the common template case); the trailing-comma form is
    # what `ash_authentication_phoenix.install` emits.
    defp drop_register_path(source) do
      content = Rewrite.Source.get(source, :content)
      updated = String.replace(content, ~r/register_path:\s*"[^"]+",[ \t]*\n[ \t]*/, "")
      Rewrite.Source.update(source, :content, updated)
    end

    defp note_next_steps(igniter, options) do
      example_lines =
        if options[:example] do
          """

          Example resources (--example, on by default):

            * lib/<app>/telemetry/outdoor_temperature.ex   sensor stream
            * lib/<app>/devices/device_shadow.ex           MQTT shadow resource
          """
        else
          ""
        end

      auth_strategy = options[:auth_strategy] || @default_auth_strategy

      Igniter.add_notice(igniter, """
      Soot installed.
      #{example_lines}
      Next steps (Postgres must be reachable as configured in config/dev.exs):

        mix ash.setup                      # create the database, run migrations
        mix ash_pki.init --out priv/pki    # CA hierarchy + server certificate
        mix soot.seed --demo               # tenant, admin user, demo devices
        mix phx.server

      Sign in at /sign-in (auth strategy: #{auth_strategy}). With the
      default magic-link flow the email shows up in /dev/mailbox.
      The admin UI is at /admin.

      Devices talk to /enroll, /ingest and /.well-known/soot/contract
      over mutual TLS. Once priv/pki/server_chain.pem exists the app
      also listens on https://localhost:4443 for them
      (SOOT_DEVICE_PORT, SOOT_TLS_CERT, SOOT_TLS_KEY, SOOT_TLS_CA).

      Telemetry needs ClickHouse tables and devices need a contract
      bundle; the README of the soot repository has the commands
      (`mix soot_telemetry.migrate`, `mix soot.contracts.build`,
      `mix soot.broker.gen_config`).

      Also read from the environment in config/runtime.exs:
        SOOT_BROKER_URL / _CA / _CERT / _KEY   MQTT broker connection
        SOOT_CH_URL / _DATABASE / _USER / _PASSWORD   ClickHouse connection
      """)
    end
  end
else
  defmodule Mix.Tasks.Soot.Install do
    @shortdoc "#{__MODULE__.Docs.short_doc()} | Install `igniter` to use"
    @moduledoc __MODULE__.Docs.long_doc()

    use Mix.Task

    def run(_argv) do
      Mix.shell().error("""
      The task `soot.install` requires igniter. Add `{:igniter, "~> 0.9"}`
      to your project deps and try again, or invoke via:

          mix igniter.install soot

      For more information, see https://hexdocs.pm/igniter
      """)

      exit({:shutdown, 1})
    end
  end
end
