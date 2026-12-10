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

      * With `--example`, `<App>.Segments.CpuFiveMinute`: a segment
        (five-minute rollup per tenant and device) over the `cpu`
        stream that `soot_telemetry.install` generates, listed under
        `config :soot_segments, segments:`.
      * With `--example`, the domain `<App>.Devices` with two MQTT
        declarations: `<App>.Devices.DeviceShadow` (a shadow with
        `identify`, `firmware_version`, `uptime_s`) and
        `<App>.Devices.DeviceCommands` (a `ping` command). They match
        the device `mix soot_device.install` generates.
      * `<App>.Mqtt`: the backend's MQTT connection (`Soot.MQTT`),
        started when `SOOT_MQTT_URL` is set. It stores what devices
        report in `SootCore.DeviceShadow`, publishes desired state
        changed with `SootCore.Shadows.put_desired/3` (registered under
        `config :soot_core, :shadow_desired_subscribers`), serves
        declared `action`s and sends `command`s
        (`<App>.Mqtt.send_command/5`).
      * `<App>.DeviceListener`: an HTTPS listener (default port 4443)
        on the same endpoint that asks for a client certificate,
        started once `priv/pki/server_chain.pem` exists. The device
        endpoints (`/enroll`, `/ingest`, `/.well-known/soot/contract`)
        only answer there.
      * `scope "/crl"` in the router (`AshPki.Plug.CRL`) and
        `config :ash_pki, :crl_base_url`, so issued certificates name a
        CRL distribution point that exists.
      * `config/runtime.exs`, all read from the environment: the broker
        address for the contract bundle (`config :soot_contracts,
        :broker`), the CRL base URL, the `/broker/auth` secret outside
        `:prod`, ClickHouse, and the two listeners above.
      * One migration for everything the composed installers
        generated, `install_soot`, instead of one per installer,
        formatted the way `mix format` leaves it.
      * On the generated `User`: `:role`, `:tenant_id`, an
        admin-provisioning action, and public registration disabled.

    ## Running it again

    `mix soot.install` can be run again in a project it was run in
    before, for instance after updating the Soot libraries: what
    exists is left as it is (the generated modules, the secrets in
    `config/dev.exs` and `config/test.exs`, the policies on `User`),
    and only what a newer installer adds is written. On a project
    nothing has changed in, a second run changes nothing.

    ## Example

    ```bash
    #{example()}
    ```

    ## Options

    * `--example` / `--no-example` — when set (default: ON), each
      child installer runs with `--example` so the generated project
      is populated with illustrative resources (outdoor temperature
      stream, CPU segment, device shadow, `ping` command). Pass `--no-example` for a clean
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
    @forced_top_level_deps [{:ash_postgres, "~> 2.16"}]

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
      |> name_codegen()
      |> ensure_citext_extension()
      |> generate_example_mqtt_resources(options)
      |> generate_example_segment(options)
      |> add_mqtt_runtime(options)
      |> mount_crl()
      |> patch_soot_runtime_config()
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
            compose_child(igniter, task, child_argv(task, argv, options))
        end
      end)
    end

    defp compose_child(igniter, "ash.install" = task, argv),
      do: keep_generated_secrets(igniter, &Igniter.compose_task(&1, task, argv))

    defp compose_child(igniter, task, argv), do: Igniter.compose_task(igniter, task, argv)

    # `ash.install` writes a new random `config :ash,
    # keyset_signing_secret:` into config/dev.exs and config/test.exs
    # every time it runs, replacing the one it wrote before. On a
    # project that already has one, running the installer again would
    # change a secret (and the files) for nothing, so whatever value the
    # two files hold before `ash.install` is put back after it.
    @secret_files ["config/dev.exs", "config/test.exs"]
    @secret_key :keyset_signing_secret

    defp keep_generated_secrets(igniter, compose) do
      {igniter, kept} =
        Enum.reduce(@secret_files, {igniter, []}, fn path, {igniter, kept} ->
          case existing_secrets(igniter, path) do
            {igniter, []} -> {igniter, kept}
            {igniter, values} -> {igniter, [{path, values} | kept]}
          end
        end)

      Enum.reduce(kept, compose.(igniter), fn {path, values}, igniter ->
        Igniter.update_elixir_file(igniter, path, &{:ok, put_secrets(&1, values)})
      end)
    end

    # Every value of `keyset_signing_secret` in the file, in order.
    defp existing_secrets(igniter, path) do
      if Igniter.exists?(igniter, path) do
        igniter = Igniter.include_existing_file(igniter, path)

        case Rewrite.source(igniter.rewrite, path) do
          {:ok, source} -> {igniter, secrets_in(Rewrite.Source.get(source, :quoted))}
          _ -> {igniter, []}
        end
      else
        {igniter, []}
      end
    end

    defp secrets_in(quoted) do
      {_zipper, values} =
        quoted
        |> Sourceror.Zipper.zip()
        |> Sourceror.Zipper.traverse([], fn zipper, values ->
          case secret_value(zipper) do
            {:ok, at_value} -> {zipper, [Sourceror.Zipper.node(at_value) | values]}
            :error -> {zipper, values}
          end
        end)

      Enum.reverse(values)
    end

    # Puts `values` back, one per place the file sets the secret. A file
    # that sets it in a different number of places than before is left
    # as the installer wrote it.
    defp put_secrets(zipper, values) do
      {restored, rest} =
        zipper
        |> Sourceror.Zipper.topmost()
        |> Sourceror.Zipper.traverse(values, fn zipper, values ->
          case {secret_value(zipper), values} do
            {:error, values} ->
              {zipper, values}

            {{:ok, at_value}, [value | rest]} ->
              {at_value |> Sourceror.Zipper.replace(value) |> Sourceror.Zipper.up(), rest}

            {{:ok, _at_value}, _none_left} ->
              {zipper, :more_than_before}
          end
        end)

      if rest == [], do: restored, else: zipper
    end

    # The zipper at the value when `zipper` is at a place that sets the
    # secret: `keyset_signing_secret: value` in a keyword list, or
    # `config :ash, :keyset_signing_secret, value`.
    defp secret_value(zipper) do
      if secret_node?(Sourceror.Zipper.node(zipper)) do
        {:ok, zipper |> Sourceror.Zipper.down() |> Sourceror.Zipper.rightmost()}
      else
        :error
      end
    end

    defp secret_node?({:config, _, [app, key, _value]}),
      do: literal(app) == :ash and literal(key) == @secret_key

    defp secret_node?({key, _value}), do: literal(key) == @secret_key
    defp secret_node?(_), do: false

    defp literal({:__block__, _, [value]}), do: value
    defp literal(value), do: value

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

    # Every composed installer that generates Postgres resources queues
    # an `ash.codegen <name>` of its own (`ash_postgres.install` an
    # `initialize`), to run once the install has been written. For one
    # install that is one migration, named after this installer:
    # `install_soot`, or `install_soot_2`, ... when the project already
    # has a migration of that name (Ecto refuses two with one name),
    # which is the case when a re-run generates something again.
    #
    # The migration is then formatted once more. `mix ash.codegen` runs
    # the formatter over what it generates, but one pass leaves a
    # `references(...)` column as `), null: false` on one line, which a
    # second pass (and so `mix format --check-formatted` in the
    # project) breaks in two. It runs last, when the migration exists.
    @codegen_name "install_soot"
    @migrations "priv/*/migrations/*.exs"

    defp name_codegen(igniter) do
      case Enum.split_with(igniter.tasks, &match?({"ash.codegen", _}, &1)) do
        {[], _others} ->
          igniter

        {_codegen, others} ->
          %{igniter | tasks: others}
          |> Igniter.add_task("ash.codegen", [unique_codegen_name(igniter)])
          |> Igniter.add_task("format", [@migrations])
      end
    end

    defp unique_codegen_name(igniter) do
      taken = migration_names(igniter)

      1
      |> Stream.iterate(&(&1 + 1))
      |> Stream.map(fn
        1 -> @codegen_name
        n -> "#{@codegen_name}_#{n}"
      end)
      |> Enum.find(&(&1 not in taken))
    end

    # Names of the migrations the project has, on disk or written in
    # this run: `priv/<repo>/migrations/<timestamp>_<name>.exs`.
    defp migration_names(igniter) do
      # Under Igniter's test mode the project is a map of files.
      on_disk =
        if igniter.assigns[:test_mode?],
          do: Map.keys(igniter.assigns[:test_files] || %{}),
          else: Path.wildcard("priv/*/migrations/*.exs")

      in_run = igniter.rewrite |> Rewrite.sources() |> Enum.map(&Rewrite.Source.get(&1, :path))

      for path <- on_disk ++ in_run,
          [_, name] <- [Regex.run(~r{(?:^|/)priv/[^/]+/migrations/\d+_(.+)\.exs$}, path)],
          into: MapSet.new(),
          do: name
    end

    # With `--example`: the MQTT declarations that go with the device
    # `mix soot_device.install` generates (a shadow with `identify`,
    # `firmware_version` and `uptime_s`, and a `ping` command), in a
    # domain of their own.
    defp generate_example_mqtt_resources(igniter, options) do
      if options[:example] do
        app = Igniter.Project.Application.app_name(igniter)
        domain = Igniter.Project.Module.module_name(igniter, "Devices")
        shadow = Igniter.Project.Module.module_name(igniter, "Devices.DeviceShadow")
        commands = Igniter.Project.Module.module_name(igniter, "Devices.DeviceCommands")

        igniter
        |> create_module_unless_exists(domain, """
        @moduledoc \"\"\"
        What devices and the backend say to each other over MQTT: the
        resources with `mqtt` and `mqtt_shadow` sections. They hold no
        rows; the declarations are what the broker ACL
        (`mix soot.broker.gen_config`), the contract bundle
        (`mix soot.contracts.build`) and `#{inspect(Igniter.Project.Module.module_name(igniter, "Mqtt"))}`
        are built from.

        Generated by `mix soot.install --example`. This file is yours.
        \"\"\"

        use Ash.Domain, otp_app: :#{app}

        resources do
          resource #{inspect(shadow)}
          resource #{inspect(commands)}
        end
        """)
        |> create_module_unless_exists(shadow, """
        @moduledoc \"\"\"
        The device shadow as it travels over MQTT.

          * desired (set by the backend, applied by the device):
            `identify`, a flag that makes the device show itself
            (blink an LED, sound a buzzer);
          * reported (sent by the device): `identify` as applied,
            `firmware_version` and `uptime_s`.

        The state itself is the device's `SootCore.DeviceShadow` row:
        change the desired state with `SootCore.Shadows.put_desired/3`
        and read what the device reported from the same row.

        Generated by `mix soot.install --example`. This file is yours;
        after changing it run `mix soot.broker.gen_config` and
        `mix soot.contracts.build` again.
        \"\"\"

        use Ash.Resource,
          otp_app: :#{app},
          domain: #{inspect(domain)},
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
        """)
        |> create_module_unless_exists(commands, """
        @moduledoc \"\"\"
        Commands the backend sends to a device. A `command` is handled
        by the device; an `action` would be a request the device sends
        and the backend serves.

            #{inspect(Igniter.Project.Module.module_name(igniter, "Mqtt"))}.send_command(#{inspect(commands)}, :ping, device)
            #=> {:ok, "pong"}

        Generated by `mix soot.install --example`. This file is yours;
        after changing it run `mix soot.broker.gen_config` and
        `mix soot.contracts.build` again.
        \"\"\"

        use Ash.Resource,
          otp_app: :#{app},
          domain: #{inspect(domain)},
          extensions: [AshMqtt.Resource]

        mqtt do
          qos 1
          payload_format :json

          # Answered by the device with "pong".
          command :ping,
            topic: "tenants/:tenant_id/devices/:device_id/cmd/ping",
            reply: true,
            timeout: 5_000
        end

        attributes do
          uuid_primary_key :id
        end
        """)
        |> Igniter.Project.Config.configure(
          "config.exs",
          app,
          [:ash_domains],
          [domain],
          updater: fn list -> Igniter.Code.List.append_new_to_list(list, domain) end
        )
      else
        igniter
      end
    end

    # With `--example`: one segment over the `cpu` stream that
    # `soot_telemetry.install` generates, listed under
    # `config :soot_segments, segments:` so that
    # `mix soot_segments.migrate` finds it. Five-minute buckets: a
    # device uploads its CPU samples every five minutes, so a new
    # install shows rollup rows as soon as it shows telemetry.
    defp generate_example_segment(igniter, options) do
      cpu = Igniter.Project.Module.module_name(igniter, "Telemetry.Cpu")
      segment = Igniter.Project.Module.module_name(igniter, "Segments.CpuFiveMinute")
      {cpu?, igniter} = Igniter.Project.Module.module_exists(igniter, cpu)

      if options[:example] && cpu? do
        igniter
        |> create_module_unless_exists(segment, """
        @moduledoc \"\"\"
        CPU load per device in five-minute buckets: a rollup of the
        `cpu` telemetry stream that ClickHouse keeps up to date as
        batches arrive (a materialized view into the table
        `segment_cpu_five_minute_v1`).

            #{inspect(segment)}
            |> SootSegments.Query.sql(from: ~U[2026-01-01 00:00:00Z], metrics: [:load_1m_avg])

        returns the SQL that reads it. After changing this file run
        `mix soot_segments.migrate`: a changed definition becomes a new
        version with a table of its own (`..._v2`), filled from the
        rows already in `telemetry_cpu`.

        Generated by `mix soot.install --example`. This file is yours.
        A segment of your own is a module like this one, added to
        `config :soot_segments, segments: [...]` in `config/config.exs`.
        \"\"\"

        use SootSegments.Segment.Definition

        segment do
          name :cpu_five_minute
          source_stream #{inspect(cpu)}
          granularity :five_minute
          retention months: 24

          dimensions do
            dimension :tenant_id
            dimension :device_id
          end

          metrics do
            metric :load_1m_avg, :avg, column: :load_1m
            metric :load_1m_p95, :quantile, column: :load_1m, q: 0.95
            metric :samples, :count
          end
        end
        """)
        |> Igniter.Project.Config.configure(
          "config.exs",
          :soot_segments,
          [:segments],
          [segment],
          updater: fn list -> Igniter.Code.List.append_new_to_list(list, segment) end
        )
      else
        igniter
      end
    end

    defp create_module_unless_exists(igniter, module, body) do
      {exists?, igniter} = Igniter.Project.Module.module_exists(igniter, module)
      if exists?, do: igniter, else: Igniter.Project.Module.create_module(igniter, module, body)
    end

    # The backend's own MQTT side: `<App>.Mqtt` around `Soot.MQTT`
    # (broker connection, shadow bridge, action listener, commands),
    # its place in the supervision tree, and the hook that publishes a
    # changed desired state.
    defp add_mqtt_runtime(igniter, options) do
      app = Igniter.Project.Application.app_name(igniter)
      {igniter, endpoint} = endpoint_module(igniter)
      mqtt = Igniter.Project.Module.module_name(igniter, "Mqtt")
      {exists?, igniter} = Igniter.Project.Module.module_exists(igniter, mqtt)

      resources =
        if options[:example] do
          [
            Igniter.Project.Module.module_name(igniter, "Devices.DeviceShadow"),
            Igniter.Project.Module.module_name(igniter, "Devices.DeviceCommands")
          ]
        else
          []
        end

      if exists? do
        igniter
      else
        igniter
        |> Igniter.Project.Module.create_module(mqtt, """
        @moduledoc \"\"\"
        The backend's connection to the MQTT broker and what runs on it
        (see `Soot.MQTT`):

          * what devices report on their shadow topics is stored in
            `SootCore.DeviceShadow`, and they are sent the delta to
            their desired state;
          * a desired state changed with `SootCore.Shadows.put_desired/3`
            is published to the device (`desired_changed/1`, registered
            under `config :soot_core, :shadow_desired_subscribers`);
          * `action`s declared on the resources are served;
          * `send_command/5` sends a declared `command` to a device.

        The resources are listed in `config/config.exs`, the connection
        in `config/runtime.exs`, both under `config :#{app}, #{inspect(mqtt)}`:
        `SOOT_MQTT_URL` (`mqtt://host:1883` or `mqtts://host:8883`),
        `SOOT_MQTT_USERNAME` (default `backend`), `SOOT_MQTT_PASSWORD`,
        `SOOT_MQTT_CA` and `SOOT_MQTT_SHARE_GROUP`. The user has to be a
        backend user of the broker (`mix soot.broker.gen_config
        --backend-user`). On more than one node set the share group, to
        the same value everywhere; on Mosquitto it must be a long random
        secret.

        Nothing is started without `SOOT_MQTT_URL`, and like the endpoint
        it only runs when the endpoint serves (`mix phx.server`, or
        `server: true`), not for every mix task that boots the
        application. The application starts whether or not the broker
        can be reached; the connection is retried in the background.

        Generated by `mix soot.install`. You own this file.
        \"\"\"

        def child_spec(_opts) do
          config = Application.get_env(:#{app}, __MODULE__, [])
          config = if serving?(), do: config, else: Keyword.delete(config, :url)
          Soot.MQTT.child_spec([name: __MODULE__] ++ config)
        end

        @doc \"\"\"
        Send the declared command `command` of `resource` to a device
        and, for a `reply: true` command, wait for its answer.

        `device` is a device record (or a map with `:tenant_id` and
        `:device_id`); `payload` is encoded in the command's payload
        format. Returns `:ok` for a command without a reply,
        `{:ok, reply}`, `{:error, :timeout}` when the device did not
        answer in time, or `{:error, :disconnected}` without a broker
        connection. See `Soot.MQTT.send_command/6`.

            {:ok, device} = SootCore.device().get_by_serial(tenant_id, "DEMO-0001", actor: admin)
            #{inspect(mqtt)}.send_command(#{inspect(List.last(resources) || MyApp.Devices.DeviceCommands)}, :ping, device)
        \"\"\"
        def send_command(resource, command, device, payload \\\\ nil, opts \\\\ []) do
          Soot.MQTT.send_command(__MODULE__, resource, command, device, payload, opts)
        end

        @doc \"\"\"
        Called by `soot_core` after the desired state of a device shadow
        changed; publishes it on the device's `desired` topic.
        \"\"\"
        def desired_changed(event), do: Soot.MQTT.publish_desired(__MODULE__, event)

        @doc "Whether the backend is connected to the broker right now."
        def connected?, do: Soot.MQTT.connected?(__MODULE__)

        # The same condition Phoenix uses to decide whether an endpoint
        # starts its listeners.
        defp serving? do
          Application.get_env(:phoenix, :serve_endpoints, false) or
            Keyword.get(Application.get_env(:#{app}, #{inspect(endpoint)}, []), :server, false)
        end
        """)
        |> Igniter.Project.Application.add_new_child(mqtt, after: [endpoint])
        |> Igniter.Project.Config.configure_new("config.exs", app, [mqtt, :resources], resources)
        |> register_desired_subscriber(mqtt)
        |> mqtt_runtime_config(app, mqtt)
      end
    end

    # `config :soot_core, shadow_desired_subscribers: [{<App>.Mqtt, :desired_changed, []}]`,
    # added to whatever the list already holds.
    defp register_desired_subscriber(igniter, mqtt) do
      subscriber = Sourceror.parse_string!("{#{inspect(mqtt)}, :desired_changed, []}")

      Igniter.Project.Config.configure(
        igniter,
        "config.exs",
        :soot_core,
        [:shadow_desired_subscribers],
        {:code, Sourceror.parse_string!("[{#{inspect(mqtt)}, :desired_changed, []}]")},
        updater: fn list -> Igniter.Code.List.append_new_to_list(list, subscriber) end
      )
    end

    defp mqtt_runtime_config(igniter, app, mqtt) do
      append_runtime_code(igniter, "SOOT_MQTT_URL", """
      # The backend's own MQTT connection (#{inspect(mqtt)}). Added by `mix soot.install`.
      # Not started unless SOOT_MQTT_URL is set: mqtt://host:1883 or mqtts://host:8883.
      if soot_mqtt_url = System.get_env("SOOT_MQTT_URL") do
        config :#{app}, #{inspect(mqtt)},
          url: soot_mqtt_url,
          username: System.get_env("SOOT_MQTT_USERNAME", "backend"),
          password: System.get_env("SOOT_MQTT_PASSWORD"),
          # CA certificates the broker's certificate is checked against (mqtts)
          cacertfile: System.get_env("SOOT_MQTT_CA"),
          # shared-subscription group of the action listener; set it when
          # running more than one node
          share_group: System.get_env("SOOT_MQTT_SHARE_GROUP")
      end
      """)
    end

    # `forward "/crl", AshPki.Plug.CRL`: where relying parties (a broker,
    # a proxy) fetch the revocation lists. CRLs are public, signed
    # documents, so the scope has no pipeline.
    defp mount_crl(igniter) do
      {igniter, router} = Igniter.Libs.Phoenix.select_router(igniter)

      cond do
        is_nil(router) ->
          igniter

        router_mentions?(igniter, router, "AshPki.Plug.CRL") ->
          igniter

        true ->
          Igniter.Libs.Phoenix.add_scope(
            igniter,
            "/crl",
            """
            # Certificate revocation lists, at the URL issued certificates
            # name (`config :ash_pki, :crl_base_url`). Public by nature.
            forward "/", AshPki.Plug.CRL
            """,
            router: router
          )
      end
    end

    defp router_mentions?(igniter, router, text) do
      path = Igniter.Project.Module.proper_location(igniter, router)

      case Rewrite.source(igniter.rewrite, path) do
        {:ok, source} -> Rewrite.Source.get(source, :content) =~ text
        _ -> false
      end
    end

    # Settings in `config/runtime.exs` that tie the libraries together,
    # read from the environment so one release works everywhere:
    #
    #   * `config :soot_contracts, :broker`: the broker address devices
    #     are told in the contract bundle (`broker.json`);
    #   * `config :ash_pki, :crl_base_url`: the public URL of the `/crl`
    #     scope, written into every certificate issued from then on;
    #   * `config :soot_core, :broker_auth_secret` outside `:prod`
    #     (`soot_core.install` requires it in `:prod`).
    defp patch_soot_runtime_config(igniter) do
      append_runtime_code(igniter, "SOOT_BROKER_HOST", """
      # Added by `mix soot.install`.
      #
      # The MQTT broker devices connect to. It goes into the contract bundle
      # (broker.json) when `mix soot.contracts.build` runs; the broker's
      # certificate has to carry this host name.
      config :soot_contracts,
        broker: [
          host: System.get_env("SOOT_BROKER_HOST", "localhost"),
          port: String.to_integer(System.get_env("SOOT_BROKER_PORT", "8883")),
          tls: true
        ]

      # Public URL of the `/crl` scope in the router. Certificates issued
      # from now on name `<this>/<ca id>.crl` as their CRL distribution point.
      config :ash_pki,
        crl_base_url:
          System.get_env(
            "SOOT_CRL_BASE_URL",
            "http://localhost:\#{System.get_env("PORT", "4000")}/crl"
          )

      # Shared secret of POST /broker/auth, the endpoint an EMQX broker asks
      # whether a client certificate belongs to the client id and username it
      # claims (at least 32 bytes; required in :prod, see above).
      if config_env() != :prod and System.get_env("SOOT_BROKER_AUTH_SECRET") do
        config :soot_core, broker_auth_secret: System.get_env("SOOT_BROKER_AUTH_SECRET")
      end
      """)
    end

    # Appends `code` to config/runtime.exs unless the file already
    # mentions `marker`.
    defp append_runtime_code(igniter, marker, code) do
      Igniter.update_elixir_file(igniter, "config/runtime.exs", fn zipper ->
        if zipper |> Sourceror.Zipper.topmost_root() |> Macro.to_string() =~ marker do
          {:ok, zipper}
        else
          {:ok, Igniter.Code.Common.add_code(zipper, code)}
        end
      end)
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

      append_runtime_code(igniter, "SOOT_DEVICE_PORT", code)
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
        |> add_register_admin_policy(user_module)
        |> disable_registration_in_user(user_module)
      else
        igniter
      end
    end

    # `Ash.Resource.Igniter.add_policy/4` appends whether or not the
    # resource already has the policy, so it is only called for a User
    # without a policy on `:register_admin`.
    @register_admin_policy ~r/\bpolicy\s*\(?\s*action\s*\(?\s*:register_admin\b/

    defp add_register_admin_policy(igniter, user_module) do
      if module_source(igniter, user_module) =~ @register_admin_policy do
        igniter
      else
        Ash.Resource.Igniter.add_policy(
          igniter,
          user_module,
          quote(do: action(:register_admin)),
          quote do
            authorize_if(actor_attribute_equals(:part, :seed))
            authorize_if(actor_attribute_equals(:role, :admin))
          end
        )
      end
    end

    defp module_source(igniter, module) do
      case Igniter.Project.Module.find_module(igniter, module) do
        {:ok, {_igniter, source, _zipper}} -> Rewrite.Source.get(source, :content)
        {:error, _igniter} -> ""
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
            * lib/<app>/devices/device_shadow.ex           MQTT shadow
            * lib/<app>/devices/device_commands.ex         MQTT command `ping`
            * lib/<app>/segments/cpu_five_minute.ex        five-minute rollup of the cpu stream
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
      bundle:

        mix soot.clickhouse.migrate        # stream tables, then segments
        mix soot.contracts.build --signing-ca intermediate

      The README of the soot repository continues from there
      (`mix soot.broker.gen_config`, enrolling a device).

      MQTT: the README has the broker setup (ACL, certificate check,
      contract bundle). The backend connects once SOOT_MQTT_URL is set
      (<App>.Mqtt).

      Also read from the environment in config/runtime.exs:
        SOOT_MQTT_URL / _USERNAME / _PASSWORD / _CA / _SHARE_GROUP   the backend's broker connection
        SOOT_BROKER_HOST / _PORT          broker address devices are told (contract bundle)
        SOOT_BROKER_AUTH_SECRET           shared secret of POST /broker/auth
        SOOT_CRL_BASE_URL                 public URL of /crl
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
