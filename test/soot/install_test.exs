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

      assert {:ash_postgres, "~> 2.6"} in info.installs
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

  describe "broker runtime config" do
    test "patches runtime.exs with :ash_mqtt connection config from env" do
      result =
        setup_project()
        |> Igniter.compose_task("soot.install", [])

      diff = diff(result, only: "config/runtime.exs")

      assert diff =~ ":ash_mqtt"
      assert diff =~ ~s|System.get_env("SOOT_BROKER_URL"|
      assert diff =~ ~s|"ssl://localhost:8883"|
      assert diff =~ ~s|System.get_env("SOOT_BROKER_CA"|
      assert diff =~ ~s|"priv/pki/trust_bundle.pem"|
      assert diff =~ ~s|System.get_env("SOOT_BROKER_CERT"|
      assert diff =~ ~s|System.get_env("SOOT_BROKER_KEY"|
    end

    test "is idempotent on runtime.exs" do
      setup_project()
      |> Igniter.compose_task("soot.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot.install", [])
      |> assert_unchanged("config/runtime.exs")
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
    test "generates the example DeviceShadow resource by default" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot.install", [])

      assert_creates(result, "lib/test/devices/device_shadow.ex")

      diff = diff(result, only: "lib/test/devices/device_shadow.ex")
      assert diff =~ "use Ash.Resource"
      assert diff =~ "AshMqtt.Shadow"
      assert diff =~ ":weather_enabled"
      assert diff =~ ":weather_interval_s"
      assert diff =~ ":label"
    end

    test "does not generate DeviceShadow when --no-example is passed" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot.install", ["--no-example"])

      refute_creates(result, "lib/test/devices/device_shadow.ex")
    end
  end
end
