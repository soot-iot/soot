defmodule Mix.Tasks.Soot.InstallTest do
  use ExUnit.Case, async: false

  import Igniter.Test

  @router """
  defmodule TestWeb.Router do
    use TestWeb, :router

    pipeline :browser do
      plug :accepts, ["html"]
      plug :fetch_session
      plug :fetch_live_flash
      plug :put_root_layout, html: {TestWeb.Layouts, :root}
      plug :protect_from_forgery
      plug :put_secure_browser_headers
    end

    scope "/", TestWeb do
      pipe_through :browser
      get "/", PageController, :home
    end
  end
  """

  @endpoint """
  defmodule TestWeb.Endpoint do
    use Phoenix.Endpoint, otp_app: :test

    plug TestWeb.Router
  end
  """

  defp setup_project do
    test_project(
      files: %{
        "lib/test_web/endpoint.ex" => @endpoint,
        "lib/test_web/router.ex" => @router
      }
    )
    |> Igniter.Project.Application.create_app(Test.Application)
    |> apply_igniter!()
    # Igniter's test_project uses globs that don't match Path.expand'd
    # paths, so the rewrite source set is empty after apply_igniter!.
    # Manually include the files we need module discovery to find.
    |> Igniter.include_existing_file("lib/test_web/router.ex")
    |> Igniter.include_existing_file("lib/test_web/endpoint.ex")
  end

  describe "info/2" do
    test "declares the per-library installers in the documented order" do
      info = Mix.Tasks.Soot.Install.info([], nil)

      assert info.composes == [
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
    end

    test "exposes the documented option schema and aliases" do
      info = Mix.Tasks.Soot.Install.info([], nil)

      assert info.schema == [example: :boolean, yes: :boolean, auth_strategy: :string]
      assert info.defaults[:auth_strategy] == "magic_link"
      assert info.aliases == [y: :yes, e: :example]
      assert info.group == :soot
    end

    test "declares ash_postgres in installs so the task is loadable when composed" do
      # `:ash_postgres` is an optional transitive of `:ash_authentication`,
      # so mix won't pull it on its own. Putting it in `info.installs`
      # makes igniter add it to the consumer's mix.exs (and run
      # `mix deps.get`) before `ash_postgres.install` would be composed
      # by `soot.install`, so the task is available.
      info = Mix.Tasks.Soot.Install.info([], nil)

      assert {:ash_postgres, "~> 2.16"} in info.installs
    end

    test "long_doc shows the single-flag bootstrap command" do
      doc = Mix.Tasks.Soot.Install.Docs.long_doc()

      assert doc =~ "--install gettext@1.0.2,soot@github:soot-iot/soot"
      refute doc =~ "db_connection"
    end
  end

  describe "register_path stripping (typical sign_in_route shape)" do
    # Keep the regex tight enough that the result is parseable Elixir.
    # `ash_authentication_phoenix.install` typically generates the
    # `sign_in_route` call with no parens and `register_path:` as the
    # first kwarg, and that's what the install task strips.
    @router_with_sign_in """
    defmodule TestWeb.Router do
      use TestWeb, :router

      scope "/", TestWeb do
        sign_in_route register_path: "/register",
                      reset_path: "/reset",
                      auth_routes_prefix: "/auth",
                      on_mount: [{TestWeb.LiveUserAuth, :live_no_user}]
      end
    end
    """

    test "drops register_path: kwarg and the result is parseable Elixir" do
      project =
        test_project(files: %{"lib/test_web/router.ex" => @router_with_sign_in})
        |> Igniter.Project.Application.create_app(Test.Application)
        |> apply_igniter!()
        |> Igniter.include_existing_file("lib/test_web/router.ex")
        |> Igniter.compose_task("soot.install", [])

      content =
        project.rewrite.sources["lib/test_web/router.ex"]
        |> Rewrite.Source.get(:content)

      refute content =~ "register_path:"
      assert content =~ "sign_in_route"
      assert content =~ "reset_path:"

      # Crucially: still parses as Elixir. The formatter would have
      # rejected my regex output otherwise (cf. soot#14 CI failure
      # before this regex was tightened).
      assert {:ok, _ast} = Code.string_to_quoted(content)
    end
  end

  describe "rewrite_sign_in_with_magic_link/1" do
    # Mirrors the action block `mix ash_authentication.add_strategy magic_link`
    # emits. AshAuthentication's verifier rejects an action of type
    # `:create` named `:sign_in_with_magic_link` once
    # `registration_enabled?` is false, so when the soot install
    # flips that flag we have to flip the action too.
    @generated_user """
    defmodule Test.Accounts.User do
      use Ash.Resource

      actions do
        defaults [:read]

        create :sign_in_with_magic_link do
          description "Sign in or register a user with magic link."

          argument :token, :string do
            description "The token from the magic link that was sent to the user"
            allow_nil? false
          end

          argument :remember_me, :boolean do
            description "Whether to generate a remember me token"
            allow_nil? true
          end

          upsert? true
          upsert_identity :unique_email
          upsert_fields [:email]

          # Uses the information from the token to create or sign in the user
          change AshAuthentication.Strategy.MagicLink.SignInChange

          change {AshAuthentication.Strategy.RememberMe.MaybeGenerateTokenChange,
                  strategy_name: :remember_me}

          metadata :token, :string do
            allow_nil? false
          end
        end
      end
    end
    """

    test "swaps create→read and the result still parses as Elixir" do
      rewritten = Mix.Tasks.Soot.Install.rewrite_sign_in_with_magic_link(@generated_user)

      refute rewritten =~ "create :sign_in_with_magic_link"
      refute rewritten =~ "AshAuthentication.Strategy.MagicLink.SignInChange"
      refute rewritten =~ "argument :remember_me"
      refute rewritten =~ "upsert?"

      assert rewritten =~ "read :sign_in_with_magic_link"
      assert rewritten =~ "AshAuthentication.Strategy.MagicLink.SignInPreparation"

      assert {:ok, _ast} = Code.string_to_quoted(rewritten)
    end

    test "does not depend on what the generated block contains, and stops at its end" do
      content = """
          create :sign_in_with_magic_link do
            something_new true

            argument :token, :string do
              sensitive? true
            end
          end

          action :request_magic_link do
            run AshAuthentication.Strategy.MagicLink.Request
          end
      """

      rewritten = Mix.Tasks.Soot.Install.rewrite_sign_in_with_magic_link(content)

      refute rewritten =~ "something_new"
      assert rewritten =~ "    read :sign_in_with_magic_link do\n      description"
      assert rewritten =~ "sensitive? true"
      assert rewritten =~ "    action :request_magic_link do\n      run"
    end

    test "is a no-op when the create block isn't present" do
      content = "defmodule Foo do\n  def bar, do: :baz\nend\n"

      assert Mix.Tasks.Soot.Install.rewrite_sign_in_with_magic_link(content) == content
    end
  end

  # The router is patched by the composed installers (soot_core,
  # soot_telemetry, soot_contracts); these check the composition.
  describe "router after composing every installer" do
    test "adds the :device_mtls pipeline" do
      diff =
        setup_project()
        |> Igniter.compose_task("soot.install", [])
        |> diff(only: "lib/test_web/router.ex")

      assert diff =~ "pipeline :device_mtls do"
      assert diff =~ "AshPki.Plug.MTLS"
    end

    test "mounts the device-facing endpoints under :device_mtls" do
      setup_project()
      |> Igniter.compose_task("soot.install", [])
      |> assert_has_patch("lib/test_web/router.ex", """
      + |    pipe_through [:device_mtls]
      """)
      |> assert_has_patch("lib/test_web/router.ex", """
      + |    forward("/enroll", SootCore.Plug.Enroll)
      """)
      |> assert_has_patch("lib/test_web/router.ex", """
      + |    forward("/ingest", SootTelemetry.Plug.Ingest)
      """)
      |> assert_has_patch("lib/test_web/router.ex", """
      + |    forward("/.well-known/soot/contract", SootContracts.Plug.WellKnown)
      """)
    end

    test "is idempotent" do
      setup_project()
      |> Igniter.compose_task("soot.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot.install", [])
      |> assert_unchanged("lib/test_web/router.ex")
    end

    test "leaves the existing :browser pipeline untouched" do
      diff =
        setup_project()
        |> Igniter.compose_task("soot.install", [])
        |> diff(only: "lib/test_web/router.ex")

      refute diff =~ "- |   pipeline :browser"
      refute diff =~ "- |     plug :fetch_session"
    end
  end

  describe "runtime config that ties the libraries together" do
    setup do
      result =
        setup_project()
        |> Igniter.compose_task("soot.install", [])

      {:ok, result: result, diff: diff(result, only: "config/runtime.exs")}
    end

    test "the broker address devices are told goes into the contract bundle", %{diff: diff} do
      assert diff =~ "config :soot_contracts,"
      assert diff =~ ~s|host: System.get_env("SOOT_BROKER_HOST", "localhost")|
      assert diff =~ ~s|port: String.to_integer(System.get_env("SOOT_BROKER_PORT", "8883"))|
      assert diff =~ "tls: true"
    end

    test "issued certificates get a CRL distribution point", %{diff: diff} do
      assert diff =~ "config :ash_pki,"
      assert diff =~ "crl_base_url:"
      assert diff =~ ~s|"SOOT_CRL_BASE_URL"|
    end

    test "the /broker/auth secret is read from the environment outside :prod", %{diff: diff} do
      assert diff =~ ~s|config_env() != :prod and System.get_env("SOOT_BROKER_AUTH_SECRET")|
      assert diff =~ "config :soot_core, broker_auth_secret:"
    end

    test "the backend's MQTT connection is configured only when SOOT_MQTT_URL is set", ctx do
      assert ctx.diff =~ ~s|if soot_mqtt_url = System.get_env("SOOT_MQTT_URL") do|
      assert ctx.diff =~ "config :test, Test.Mqtt,"
      assert ctx.diff =~ ~s|username: System.get_env("SOOT_MQTT_USERNAME", "backend")|
      assert ctx.diff =~ ~s|password: System.get_env("SOOT_MQTT_PASSWORD")|
      assert ctx.diff =~ ~s|share_group: System.get_env("SOOT_MQTT_SHARE_GROUP")|
    end

    test "no longer writes connection settings nothing reads", %{diff: diff} do
      refute diff =~ ":ash_mqtt"
      refute diff =~ "SOOT_BROKER_URL"
    end

    test "is idempotent on runtime.exs" do
      setup_project()
      |> Igniter.compose_task("soot.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot.install", [])
      |> assert_unchanged("config/runtime.exs")
    end
  end

  describe "CRL endpoint" do
    test "is mounted in a scope of its own, without a pipeline" do
      result =
        setup_project()
        |> Igniter.compose_task("soot.install", [])

      router = diff(result, only: "lib/test_web/router.ex")
      assert router =~ ~s|scope "/crl" do|
      assert router =~ ~r|forward\(?\s*"/", AshPki.Plug.CRL|
    end

    test "is mounted once" do
      setup_project()
      |> Igniter.compose_task("soot.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot.install", [])
      |> assert_unchanged("lib/test_web/router.ex")
    end
  end

  describe "MQTT runtime" do
    setup do
      result =
        setup_project()
        |> Igniter.compose_task("soot.install", [])

      {:ok, result: result}
    end

    test "generates <App>.Mqtt around Soot.MQTT and starts it after the endpoint", ctx do
      assert_creates(ctx.result, "lib/test/mqtt.ex")
      mqtt = diff(ctx.result, only: "lib/test/mqtt.ex")

      assert mqtt =~ "Soot.MQTT.child_spec([name: __MODULE__] ++ config)"
      assert mqtt =~ "def send_command(resource, command, device, payload \\\\ nil, opts \\\\ [])"

      assert mqtt =~
               "def desired_changed(event), do: Soot.MQTT.publish_desired(__MODULE__, event)"

      # Only connects when the endpoint serves, not for every mix task.
      assert mqtt =~ "Application.get_env(:phoenix, :serve_endpoints, false)"

      assert diff(ctx.result, only: "lib/test/application.ex") =~ "Test.Mqtt"
    end

    test "lists the example resources and registers the desired-state hook", ctx do
      config = diff(ctx.result, only: "config/config.exs")

      assert config =~ "config :test, Test.Mqtt,"
      assert config =~ "resources: [Test.Devices.DeviceShadow, Test.Devices.DeviceCommands]"
      assert config =~ "shadow_desired_subscribers: [{Test.Mqtt, :desired_changed, []}]"
    end

    test "keeps subscribers the project already registered" do
      config = """
      import Config

      config :soot_core, shadow_desired_subscribers: [{Test.Audit, :desired_changed, []}]
      """

      result =
        test_project(
          files: %{
            "lib/test_web/endpoint.ex" => @endpoint,
            "lib/test_web/router.ex" => @router,
            "config/config.exs" => config
          }
        )
        |> Igniter.compose_task("soot.install", [])

      config = diff(result, only: "config/config.exs")
      assert config =~ ~r/\+ \|\s+\{Test.Audit, :desired_changed, \[\]\},/
      assert config =~ ~r/\+ \|\s+\{Test.Mqtt, :desired_changed, \[\]\}/
    end

    test "is added once" do
      result =
        setup_project()
        |> Igniter.compose_task("soot.install", [])
        |> apply_igniter!()
        |> Igniter.compose_task("soot.install", [])

      refute diff(result) =~ "mqtt.ex"
      assert_unchanged(result, "config/config.exs")
    end
  end

  describe "migrations" do
    test "one codegen for the whole install, named after this installer" do
      result =
        setup_project()
        |> Igniter.compose_task("soot.install", [])

      assert [{"ash.codegen", ["install_soot"]}] =
               Enum.filter(result.tasks, &match?({"ash.codegen", _}, &1))
    end

    test "the migration is formatted once more after it was generated, as the last task" do
      result =
        setup_project()
        |> Igniter.compose_task("soot.install", [])

      # `mix ash.codegen` leaves a `references(...)` column in a shape
      # `mix format --check-formatted` rejects; a second pass settles it.
      assert [{"ash.codegen", ["install_soot"]}, {"format", ["priv/*/migrations/*.exs"]}] =
               Enum.take(result.tasks, -2)
    end

    test "a name no existing migration carries" do
      result =
        test_project(
          files: %{
            "lib/test_web/endpoint.ex" => @endpoint,
            "lib/test_web/router.ex" => @router,
            "priv/repo/migrations/20260101000000_install_soot.exs" => "# earlier install\n"
          }
        )
        |> Igniter.compose_task("soot.install", [])

      assert [{"ash.codegen", ["install_soot_2"]}] =
               Enum.filter(result.tasks, &match?({"ash.codegen", _}, &1))
    end
  end

  describe "clickhouse runtime config" do
    test "patches runtime.exs with :soot_telemetry connection config from env" do
      result =
        setup_project()
        |> Igniter.compose_task("soot.install", [])

      diff = diff(result, only: "config/runtime.exs")

      assert diff =~ ":soot_telemetry"
      assert diff =~ ~s|System.get_env("SOOT_CH_URL"|
      assert diff =~ ~s|"http://localhost:8123"|
      assert diff =~ ~s|System.get_env("SOOT_CH_USER"|
      assert diff =~ ~s|"default"|
      assert diff =~ ~s|System.get_env("SOOT_CH_PASSWORD"|
      assert diff =~ ~s|System.get_env("SOOT_CH_DATABASE"|
      assert diff =~ "SootTelemetry.Writer.ClickHouse"
    end
  end

  describe "ash_postgres.install scheduling" do
    @ecto_repo """
    defmodule Test.Repo do
      use Ecto.Repo, otp_app: :test, adapter: Ecto.Adapters.Postgres
    end
    """

    # Regression for the marker false-positive that previously
    # short-circuited ash_postgres.install. `phx.new` always emits
    # `Test.Repo` (as an `Ecto.Repo`) before soot.install runs, so a
    # marker check that just looked for `Test.Repo` to exist would
    # always say "already installed" and skip ash_postgres.install,
    # leaving the Repo unconverted and missing
    # `installed_extensions/0`. ash_postgres.install must be composed
    # so it converts `Ecto.Repo` to `AshPostgres.Repo` and adds
    # `installed_extensions/0` returning `["ash-functions"]`.
    test "is not skipped when an Ecto.Repo already exists at lib/<app>/repo.ex" do
      result =
        test_project(
          files: %{
            "lib/test_web/endpoint.ex" => @endpoint,
            "lib/test_web/router.ex" => @router,
            "lib/test/repo.ex" => @ecto_repo
          }
        )
        |> Igniter.Project.Application.create_app(Test.Application)
        |> apply_igniter!()
        |> Igniter.include_existing_file("lib/test/repo.ex")
        |> Igniter.compose_task("soot.install", [])

      diff = diff(result, only: "lib/test/repo.ex")

      assert diff =~ "use AshPostgres.Repo",
             "expected ash_postgres.install to convert use Ecto.Repo to use AshPostgres.Repo"

      assert diff =~ "installed_extensions",
             "expected ash_postgres.install to add installed_extensions/0"
    end

    test "is not in the soot.install warnings as 'already installed'" do
      result =
        test_project(
          files: %{
            "lib/test_web/endpoint.ex" => @endpoint,
            "lib/test_web/router.ex" => @router,
            "lib/test/repo.ex" => @ecto_repo
          }
        )
        |> Igniter.Project.Application.create_app(Test.Application)
        |> apply_igniter!()
        |> Igniter.include_existing_file("lib/test/repo.ex")
        |> Igniter.compose_task("soot.install", [])

      ash_postgres_skip_notices =
        Enum.filter(result.notices, fn n ->
          n =~ "Skipping `mix ash_postgres.install`"
        end)

      assert ash_postgres_skip_notices == [],
             "ash_postgres.install was unexpectedly skipped: #{inspect(ash_postgres_skip_notices)}"
    end
  end

  describe "citext extension on the consumer Repo" do
    # `ash_authentication.install`'s `User` resource has a `:ci_string`
    # email attribute → AshPostgres emits a `:citext` migration column.
    # On a fresh `postgres:16`, `mix ash.setup` then crashes with
    # `type "citext" does not exist` unless `"citext"` is in
    # `installed_extensions/0`. soot.install adds it explicitly as
    # belt-and-braces (ash_authentication.install's own setup_data_layer
    # has been observed not to land in the on-disk Repo when composed
    # via the soot chain).
    @repo_with_ash_functions_only """
    defmodule Test.Repo do
      use AshPostgres.Repo, otp_app: :test

      @impl true
      def installed_extensions do
        ["ash-functions"]
      end

      @impl true
      def min_pg_version do
        %Version{major: 16, minor: 0, patch: 0}
      end
    end
    """

    defp project_with_existing_repo do
      test_project(
        files: %{
          "lib/test_web/endpoint.ex" => @endpoint,
          "lib/test_web/router.ex" => @router,
          "lib/test/repo.ex" => @repo_with_ash_functions_only
        }
      )
      |> Igniter.Project.Application.create_app(Test.Application)
      |> apply_igniter!()
      |> Igniter.include_existing_file("lib/test/repo.ex")
    end

    test "adds citext to the consumer Repo's installed_extensions/0" do
      result =
        project_with_existing_repo()
        |> Igniter.compose_task("soot.install", [])

      diff = diff(result, only: "lib/test/repo.ex")

      assert diff =~ "installed_extensions"
      assert diff =~ ~s|"citext"|
      assert diff =~ ~s|"ash-functions"|
    end

    test "is idempotent — re-running soot.install does not duplicate citext" do
      project_with_existing_repo()
      |> Igniter.compose_task("soot.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot.install", [])
      |> assert_unchanged("lib/test/repo.ex")
    end
  end

  describe "running on a project without a router" do
    test "emits a warning rather than crashing" do
      igniter =
        test_project(files: %{})
        |> Igniter.compose_task("soot.install", [])

      assert is_struct(igniter, Igniter)

      assert Enum.any?(igniter.warnings, &(&1 =~ "No Phoenix router")),
             "expected a 'No Phoenix router' warning"
    end

    test "skips ash_authentication installers under test_mode with a clear warning" do
      igniter =
        test_project(files: %{})
        |> Igniter.compose_task("soot.install", [])

      skipped =
        igniter.warnings
        |> Enum.filter(&(&1 =~ "Skipping `mix" and &1 =~ "test_mode"))
        |> Enum.map(fn warning ->
          warning
          |> String.split("`mix ", parts: 2)
          |> Enum.at(1)
          |> String.split("`", parts: 2)
          |> hd()
        end)

      # ash_authentication.install / _phoenix.install call
      # `Igniter.apply_and_fetch_dependencies/2` deep in their chain,
      # which is unavailable under `Igniter.Test.test_project/1`. The
      # other composed children behave fine in test_mode and still
      # run.
      assert "ash_authentication.install" in skipped
      assert "ash_authentication_phoenix.install" in skipped
    end
  end

  describe "next-steps notice" do
    test "always emits a Soot installed notice" do
      igniter =
        test_project(files: %{})
        |> Igniter.compose_task("soot.install", [])

      assert Enum.any?(igniter.notices, &(&1 =~ "Soot installed."))
      assert Enum.any?(igniter.notices, &(&1 =~ "mix ash.setup"))
      assert Enum.any?(igniter.notices, &(&1 =~ "/admin"))
    end

    test "names the auth strategy in the next-steps notice (default magic_link)" do
      igniter =
        test_project(files: %{})
        |> Igniter.compose_task("soot.install", [])

      assert Enum.any?(
               igniter.notices,
               &(&1 =~ "auth strategy: magic_link")
             )
    end

    test "honors an operator-supplied --auth-strategy override" do
      igniter =
        test_project(files: %{})
        |> Igniter.compose_task("soot.install", ["--auth-strategy", "password"])

      assert Enum.any?(
               igniter.notices,
               &(&1 =~ "auth strategy: password")
             )

      refute Enum.any?(
               igniter.notices,
               &(&1 =~ "auth strategy: magic_link")
             )
    end

    test "does not run the seed from the installer (the database does not exist yet)" do
      for argv <- [[], ["--no-example"]] do
        igniter =
          test_project(files: %{})
          |> Igniter.compose_task("soot.install", argv)

        refute Enum.any?(igniter.tasks, &(elem(&1, 0) == "soot.seed"))
        assert Enum.any?(igniter.notices, &(&1 =~ "mix soot.seed --demo"))
      end
    end
  end

  describe "child_argv/3" do
    alias Mix.Tasks.Soot.Install

    test "--example only reaches the Soot libraries' installers" do
      options = [example: true, auth_strategy: "magic_link"]

      assert "--example" in Install.child_argv("soot_core.install", ["--yes"], options)
      assert "--example" in Install.child_argv("soot_telemetry.install", ["-e"], options)
      refute "--example" in Install.child_argv("ash.install", ["--yes", "--example"], options)
      refute "-e" in Install.child_argv("ash_postgres.install", ["-e"], options)
    end

    test "--no-example is not forwarded and suppresses --example" do
      options = [example: false, auth_strategy: "magic_link"]

      assert Install.child_argv("soot_core.install", ["--no-example", "--yes"], options) ==
               ["--yes"]
    end

    test "--auth-strategy only reaches the authentication installers" do
      options = [example: true, auth_strategy: "password"]
      argv = ["--auth-strategy", "password", "--yes"]

      assert Install.child_argv("ash_authentication.install", argv, options) ==
               ["--yes", "--auth-strategy", "password"]

      assert Install.child_argv("cinder.install", argv, options) == ["--yes"]
      assert Install.child_argv("cinder.install", ["--auth-strategy=password"], options) == []
    end
  end

  describe "device listener" do
    test "generates <App>.DeviceListener and starts it after the endpoint" do
      result =
        setup_project()
        |> Igniter.compose_task("soot.install", [])

      assert_creates(result, "lib/test/device_listener.ex")
      listener = diff(result, only: "lib/test/device_listener.ex")

      assert listener =~ "plug: TestWeb.Endpoint, scheme: :https"
      assert listener =~ "Bandit.child_spec()"
      assert listener =~ "Application.get_env(:test, __MODULE__)"
      # Only listens when the endpoint serves, not for every mix task.
      assert listener =~ "Application.get_env(:phoenix, :serve_endpoints, false)"

      assert diff(result, only: "lib/test/application.ex") =~ "Test.DeviceListener"
    end

    test "runtime.exs configures it to ask for a client certificate, once the PKI exists" do
      result =
        setup_project()
        |> Igniter.compose_task("soot.install", [])

      diff = diff(result, only: "config/runtime.exs")

      assert diff =~ ~s|System.get_env("SOOT_DEVICE_PORT", "4443")|
      assert diff =~ "config :test, Test.DeviceListener"
      assert diff =~ "verify: :verify_peer"
      assert diff =~ "fail_if_no_peer_cert: false"
      assert diff =~ "File.exists?(soot_tls_cert)"
    end

    test "does not touch the endpoint's own configuration" do
      result =
        setup_project()
        |> Igniter.compose_task("soot.install", [])

      refute diff(result, only: "config/runtime.exs") =~ "TestWeb.Endpoint"
    end

    test "is added once" do
      result =
        setup_project()
        |> Igniter.compose_task("soot.install", [])
        |> apply_igniter!()
        |> Igniter.compose_task("soot.install", [])

      refute diff(result, only: "config/runtime.exs") =~ "SOOT_DEVICE_PORT"
      refute diff(result) =~ "device_listener.ex"
    end
  end

  describe "--example default" do
    setup do
      {:ok, result: Igniter.compose_task(test_project(files: %{}), "soot.install", [])}
    end

    test "generates the shadow the generated device reports to", %{result: result} do
      assert_creates(result, "lib/test/devices/device_shadow.ex")

      diff = diff(result, only: "lib/test/devices/device_shadow.ex")
      assert diff =~ "extensions: [AshMqtt.Shadow]"
      assert diff =~ "domain: Test.Devices"
      assert diff =~ ~s|base "tenants/:tenant_id/devices/:device_id/shadow"|
      assert diff =~ "desired_attributes [:identify]"
      assert diff =~ "reported_attributes [:identify, :firmware_version, :uptime_s]"
    end

    test "generates the ping command as a command, not an action", %{result: result} do
      assert_creates(result, "lib/test/devices/device_commands.ex")

      diff = diff(result, only: "lib/test/devices/device_commands.ex")
      assert diff =~ "extensions: [AshMqtt.Resource]"
      assert diff =~ "command :ping,"
      assert diff =~ ~s|topic: "tenants/:tenant_id/devices/:device_id/cmd/ping"|
      assert diff =~ "reply: true"
      refute diff =~ ~r/^\s*\d+\s*\|\s*action /m
    end

    test "puts both into a registered domain of the application", %{result: result} do
      assert_creates(result, "lib/test/devices.ex")

      domain = diff(result, only: "lib/test/devices.ex")
      assert domain =~ "resource Test.Devices.DeviceShadow"
      assert domain =~ "resource Test.Devices.DeviceCommands"

      assert diff(result, only: "config/config.exs") =~ "Test.Devices"
    end

    test "generates a segment over the cpu stream and lists it for the migration",
         %{result: result} do
      assert_creates(result, "lib/test/segments/cpu_five_minute.ex")

      segment = diff(result, only: "lib/test/segments/cpu_five_minute.ex")
      assert segment =~ "use SootSegments.Segment.Definition"
      assert segment =~ "source_stream Test.Telemetry.Cpu"
      assert segment =~ "granularity :five_minute"
      assert segment =~ "metric :load_1m_p95, :quantile, column: :load_1m, q: 0.95"

      assert diff(result, only: "config/config.exs") =~
               "segments: [Test.Segments.CpuFiveMinute]"
    end

    test "generates none of it when --no-example is passed" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot.install", ["--no-example"])

      refute_creates(result, "lib/test/devices/device_shadow.ex")
      refute_creates(result, "lib/test/devices/device_commands.ex")
      refute_creates(result, "lib/test/devices.ex")
      refute_creates(result, "lib/test/segments/cpu_five_minute.ex")
      assert diff(result, only: "config/config.exs") =~ "segments: []"
      assert diff(result, only: "config/config.exs") =~ "config :test, Test.Mqtt, resources: []"
    end
  end

  # A project the installer has already been run in. Under Igniter's
  # test mode the authentication installers are skipped, so the `User`
  # they generate is given here.
  describe "a second run" do
    @user """
    defmodule Test.Accounts.User do
      use Ash.Resource,
        otp_app: :test,
        domain: Test.Accounts,
        authorizers: [Ash.Policy.Authorizer]

      policies do
        policy always() do
          forbid_if always()
        end
      end

      attributes do
        uuid_primary_key :id
        attribute :email, :ci_string, allow_nil?: false, public?: true
      end

      actions do
        defaults [:read]
      end

      identities do
        identity :unique_email, [:email]
      end
    end
    """

    defp installed_project do
      test_project(
        files: %{
          "lib/test_web/endpoint.ex" => @endpoint,
          "lib/test_web/router.ex" => @router,
          "lib/test/accounts/user.ex" => @user
        }
      )
      |> Igniter.Project.Application.create_app(Test.Application)
      |> apply_igniter!()
      |> include_project_files()
      |> Igniter.compose_task("soot.install", [])
      |> apply_igniter!()
      |> include_project_files()
    end

    # See `setup_project/0`: module discovery only finds what is included.
    defp include_project_files(igniter) do
      (igniter.assigns[:test_files] || %{})
      |> Map.keys()
      |> Enum.filter(&(Path.extname(&1) in [".ex", ".exs"]))
      |> Enum.reduce(igniter, &Igniter.include_existing_file(&2, &1))
    end

    defp content(igniter, path), do: igniter.assigns[:test_files][path]

    test "the first run gives the User its register_admin policy and the project its secrets" do
      project = installed_project()

      assert content(project, "lib/test/accounts/user.ex") =~
               ~r/policy action\(?\s?:register_admin\)? do/

      assert content(project, "config/dev.exs") =~ ~r/keyset_signing_secret: "[^"]{40,}"/
      assert content(project, "config/test.exs") =~ ~r/keyset_signing_secret: "[^"]{40,}"/
    end

    test "changes nothing" do
      installed_project()
      |> Igniter.compose_task("soot.install", [])
      |> assert_unchanged()
    end

    test "keeps the keyset signing secrets ash.install generated" do
      project = installed_project()
      again = project |> Igniter.compose_task("soot.install", []) |> apply_igniter!()

      for path <- ["config/dev.exs", "config/test.exs"] do
        assert content(again, path) == content(project, path)
      end
    end

    test "keeps a secret written as `config :ash, :keyset_signing_secret, value`" do
      project = installed_project()
      files = project.assigns[:test_files]

      rewritten =
        Regex.replace(~r/,\s*keyset_signing_secret: "[^"]+"/, files["config/test.exs"], "") <>
          ~s|\nconfig :ash, :keyset_signing_secret, String.duplicate("k", 44)\n|

      refute rewritten =~ "keyset_signing_secret:"

      again =
        test_project(files: Map.put(files, "config/test.exs", rewritten))
        |> include_project_files()
        |> Igniter.compose_task("soot.install", [])

      assert_unchanged(again, ["config/dev.exs", "config/test.exs", "lib/test/accounts/user.ex"])
    end

    test "does not add a second register_admin policy" do
      again = installed_project() |> Igniter.compose_task("soot.install", []) |> apply_igniter!()

      policies =
        Regex.scan(
          ~r/policy action\(?\s?:register_admin\)? do/,
          content(again, "lib/test/accounts/user.ex")
        )

      assert length(policies) == 1
    end
  end
end
