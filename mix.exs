# emqtt (the MQTT client behind Soot.MQTT) is built without its QUIC
# transport, which nothing here uses: QUIC is the `quicer` NIF, built
# from C with cmake, which fails with GCC 15. emqtt's build reads this
# variable; Mix loads this file before it compiles any dependency of a
# project that has soot among them. See the `:quicer` entry in deps/0.
System.put_env("BUILD_WITHOUT_QUIC", "1")

defmodule Soot.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/soot-iot/soot"

  def project do
    [
      app: :soot,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      consolidate_protocols: Mix.env() == :prod,
      deps: deps(),
      description: description(),
      package: package(),
      source_url: @source_url,
      docs: docs(),
      aliases: aliases(),
      dialyzer: [
        plt_add_apps: [:mix, :ex_unit, :eex],
        plt_core_path: "priv/plts",
        plt_local_path: "priv/plts",
        ignore_warnings: ".dialyzer_ignore.exs",
        list_unused_filters?: true
      ],
      usage_rules: [
        file: "AGENTS.md",
        usage_rules: [:igniter, :usage_rules]
      ]
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp description do
    "Top-level package of the Soot IoT framework: composing installer, seed and broker tasks, integration test."
  end

  defp package do
    [
      licenses: ["MIT"],
      files: ~w(lib priv docs .formatter.exs mix.exs README.md LICENSE* CHANGELOG*),
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"
      }
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: ["README.md", "docs/SPEC.md", "docs/SCALING.md"]
    ]
  end

  defp aliases do
    [
      format: "format --migrate",
      credo: "credo --strict",
      # GHSA-w4f7-4cxr-rv3c (header splitting through cowlib's
      # structured-field encoder) lists two affected ranges: cowboy
      # < 2.16.0 and gun < 2.4.0. mix_audit 2.1 checks every range of an
      # advisory against each package it names, so it flags gun 2.8.0
      # (from emqtt) for being < 2.16.0. gun 2.8.0 is outside gun's own
      # range and is not affected. Drop the ignore once mix_audit
      # matches ranges per package.
      "deps.audit": "deps.audit --ignore-advisory-ids GHSA-w4f7-4cxr-rv3c"
    ]
  end

  defp deps do
    [
      {:ash_pki, github: "soot-iot/ash_pki", branch: "main", override: true},
      {:ash_mqtt, github: "soot-iot/ash_mqtt", branch: "main", override: true},
      {:soot_core, github: "soot-iot/soot_core", branch: "main", override: true},
      {:soot_telemetry, github: "soot-iot/soot_telemetry", branch: "main", override: true},
      {:soot_segments, github: "soot-iot/soot_segments", branch: "main", override: true},
      {:soot_contracts, github: "soot-iot/soot_contracts", branch: "main", override: true},
      {:soot_admin, github: "soot-iot/soot_admin", branch: "main", override: true},
      # The MQTT client behind `Soot.MQTT` (`AshMqtt.Runtime.Transport.EMQTT`);
      # optional in ash_mqtt. Pure Erlang as built here (see the top of
      # this file).
      # Held back through soot_admin (reasons in its mix.exs): assent
      # 0.2.13 and bcrypt_elixir 3.3.2 by ash_authentication 4.15,
      # gettext 1.0.2 by cinder 0.18.1.
      {:emqtt, "~> 1.16"},
      # emqtt's Hex package always lists quicer, the NIF of its QUIC
      # transport (1.16.2 wants 0.2.15 exactly). Mix therefore fetches
      # it, but it is neither compiled nor shipped: emqtt built with
      # BUILD_WITHOUT_QUIC does not refer to it.
      {:quicer, "0.2.15", override: true, compile: false, app: false, runtime: false},
      {:igniter, "~> 0.9", optional: true},
      # `mix soot.seed --demo` generates device keys and CSRs.
      {:x509, "~> 0.9"},

      # Dev / test
      # `ash_postgres` is an optional transitive of `:ash_authentication`,
      # not pulled in by soot's runtime deps, so the install task code
      # path that calls `AshPostgres.Igniter.{list_repos, add_postgres_extension}`
      # references an unloadable module at compile time. Pulling it in
      # under `:test` quiets the warning and lets the citext-extension
      # test exercise the real `AshPostgres.Igniter` code path against
      # an `Igniter.Test` project.
      {:ash_postgres, "~> 2.16", only: [:dev, :test]},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: [:dev], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.19", only: [:dev, :test], runtime: false},
      {:usage_rules, "~> 1.3", only: [:dev], runtime: false}
    ]
  end
end
