defmodule Soot.MixTasksTest do
  use ExUnit.Case, async: false

  @tmp Path.join(System.tmp_dir!(), "soot_mix_tasks_test")

  setup do
    File.rm_rf!(@tmp)
    File.mkdir_p!(@tmp)
    on_exit(fn -> File.rm_rf!(@tmp) end)
    :ok
  end

  describe "mix soot.new (removed)" do
    test "the template generator no longer exists" do
      refute Code.ensure_loaded?(Mix.Tasks.Soot.New)
    end

    test "the project templates were removed from priv/" do
      refute File.exists?(Path.join(:code.priv_dir(:soot) |> to_string(), "templates/project"))
    end
  end

  describe "mix soot.broker.gen_config" do
    @shadow "Soot.Test.Fixtures.Shadow"
    @commands "Soot.Test.Fixtures.Commands"

    defp gen_config(out, args) do
      capture_io(fn -> Mix.Tasks.Soot.Broker.GenConfig.run(["--out", out] ++ args) end)
    end

    defp settings(path) do
      path
      |> File.read!()
      |> String.split("\n")
      |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
    end

    test "writes the three files, bound to the device certificate by default" do
      out = Path.join(@tmp, "broker")
      gen_config(out, ["--resource", @shadow, "--resource", @commands])

      mosquitto = File.read!(Path.join(out, "mosquitto.acl"))
      assert mosquitto =~ "pattern write tenants/+/devices/%u/shadow/reported"
      assert mosquitto =~ "pattern read tenants/+/devices/%u/cmd/ping"
      assert mosquitto =~ "pattern write tenants/+/devices/%u/cmd/ping/reply/+"
      refute mosquitto =~ "%c"

      assert File.exists?(Path.join(out, "mosquitto.conf"))

      emqx = File.read!(Path.join(out, "emqx_acl.conf"))

      assert emqx =~
               ~s|{allow, all, publish, ["tenants/${username}/devices/${cert_common_name}/shadow/reported"]}.|

      assert emqx =~
               ~s|{allow, all, subscribe, ["tenants/${username}/devices/${cert_common_name}/cmd/ping"]}.|

      assert emqx =~ "{deny, all}."
      refute emqx =~ ~s|{allow, {username,|
    end

    test "--broker-dir, --server-cert and --server-key make --out the broker's directory" do
      out = Path.join(@tmp, "mosquitto")
      pki = Path.join(@tmp, "pki")
      File.mkdir_p!(pki)
      File.write!(Path.join(pki, "ca.pem"), "CA")
      File.write!(Path.join(pki, "chain.pem"), "CHAIN")
      File.write!(Path.join(pki, "key.pem"), "KEY")

      gen_config(out, [
        "--mosquitto-only",
        "--resource",
        @shadow,
        "--broker-dir",
        "/mosquitto/config/soot",
        "--backend-listener",
        "1883",
        "--persistence-dir",
        "/mosquitto/data",
        "--ca",
        Path.join(pki, "ca.pem"),
        "--server-cert",
        Path.join(pki, "chain.pem"),
        "--server-key",
        Path.join(pki, "key.pem")
      ])

      conf = settings(Path.join(out, "mosquitto.conf"))
      assert "cafile /mosquitto/config/soot/ca.pem" in conf
      assert "certfile /mosquitto/config/soot/server.pem" in conf
      assert "keyfile /mosquitto/config/soot/server.key" in conf
      assert "acl_file /mosquitto/config/soot/mosquitto.acl" in conf
      assert "password_file /mosquitto/config/soot/mosquitto.passwd" in conf
      assert "listener 1883" in conf
      assert "persistence_location /mosquitto/data/" in conf

      assert File.read!(Path.join(out, "ca.pem")) == "CA"
      assert File.read!(Path.join(out, "server.pem")) == "CHAIN"
      assert File.read!(Path.join(out, "server.key")) == "KEY"
      assert File.read!(Path.join(out, ".gitignore")) =~ "server.key"
      assert File.exists?(Path.join(out, "mosquitto.acl"))
      refute File.exists?(Path.join(out, "emqx_acl.conf"))

      assert_raise Mix.Error, ~r/must be given together/, fn ->
        gen_config(out, ["--resource", @shadow, "--server-cert", Path.join(pki, "chain.pem")])
      end
    end

    test "without --resource and without MQTT resources in the project's domains it says so" do
      assert_raise Mix.Error, ~r/no resource with an MQTT declaration/, fn ->
        gen_config(Path.join(@tmp, "none"), [])
      end
    end

    test "--identity credentials binds username and client id and writes no mosquitto.conf" do
      out = Path.join(@tmp, "broker_credentials")

      output =
        gen_config(out, ["--identity", "credentials", "--resource", "Soot.Test.Fixtures.Device"])

      assert File.read!(Path.join(out, "mosquitto.acl")) =~
               "pattern write tenants/%u/devices/+/up"

      assert File.read!(Path.join(out, "emqx_acl.conf")) =~
               ~s|{allow, all, publish, ["tenants/${username}/devices/+/up"]}.|

      refute File.exists?(Path.join(out, "mosquitto.conf"))
      assert output =~ "no mosquitto.conf"
    end

    test "rejects an unknown --identity" do
      assert_raise Mix.Error, ~r/--identity must be/, fn ->
        gen_config(Path.join(@tmp, "z"), ["--identity", "psk", "--resource", @shadow])
      end
    end

    test "a tenant-wide declaration cannot be bound to a certificate on Mosquitto" do
      out = Path.join(@tmp, "broker_unenforceable")

      assert_raise Mix.Error, ~r/Mosquitto cannot enforce/, fn ->
        gen_config(out, ["--resource", "Soot.Test.Fixtures.Device"])
      end

      gen_config(out, ["--omit-unenforceable", "--resource", "Soot.Test.Fixtures.Device"])
      refute File.read!(Path.join(out, "mosquitto.acl")) =~ ~r/^pattern .*\/up$/m

      # EMQX binds the tenant to the username, which its authenticator checks.
      gen_config(out, ["--emqx-only", "--resource", "Soot.Test.Fixtures.Device"])

      assert File.read!(Path.join(out, "emqx_acl.conf")) =~
               ~s|{allow, all, publish, ["tenants/${username}/devices/+/up"]}.|
    end

    test "--mosquitto-only skips emqx_acl.conf" do
      out = Path.join(@tmp, "broker_mosq")
      gen_config(out, ["--mosquitto-only", "--resource", @shadow])

      assert File.exists?(Path.join(out, "mosquitto.acl"))
      refute File.exists?(Path.join(out, "emqx_acl.conf"))
    end

    test "--emqx-only skips mosquitto" do
      out = Path.join(@tmp, "broker_emqx")
      gen_config(out, ["--emqx-only", "--resource", @shadow])

      refute File.exists?(Path.join(out, "mosquitto.acl"))
      refute File.exists?(Path.join(out, "mosquitto.conf"))
      assert File.exists?(Path.join(out, "emqx_acl.conf"))
    end

    test "--backend-user grants a username every topic in both files" do
      out = Path.join(@tmp, "broker_backend")
      gen_config(out, ["--backend-user", "backend", "--resource", @shadow])

      assert File.read!(Path.join(out, "mosquitto.acl")) =~ "user backend\ntopic readwrite #"

      assert File.read!(Path.join(out, "emqx_acl.conf")) =~
               ~s|{allow, {username, "backend"}, all, ["#"]}.|
    end

    test "errors out without --resource" do
      assert_raise Mix.Error, fn -> gen_config(Path.join(@tmp, "x"), []) end
    end

    test "rejects --mosquitto-only and --emqx-only together" do
      assert_raise Mix.Error, fn ->
        gen_config(Path.join(@tmp, "y"), [
          "--mosquitto-only",
          "--emqx-only",
          "--resource",
          @shadow
        ])
      end
    end

    test "raises when --mosquitto-template points at a non-existent file" do
      out = Path.join(@tmp, "broker_missing_tpl")
      missing = Path.join(@tmp, "no_such_template.eex")

      assert_raise Mix.Error, ~r/--mosquitto-template/, fn ->
        gen_config(out, ["--mosquitto-template", missing, "--resource", @shadow])
      end
    end

    test "mosquitto.conf: devices by certificate with its CN as username, the backend by password" do
      out = Path.join(@tmp, "broker_conf")
      gen_config(out, ["--mosquitto-only", "--resource", @shadow])

      settings = settings(Path.join(out, "mosquitto.conf"))

      assert "allow_anonymous false" in settings
      assert "listener 1883 127.0.0.1" in settings
      assert "password_file #{Path.join(out, "mosquitto.passwd")}" in settings
      assert "acl_file #{Path.join(out, "mosquitto.acl")}" in settings

      # The device listener and its settings come after the backend's.
      device = Enum.drop_while(settings, &(&1 != "listener 8883"))
      assert "require_certificate true" in device
      # The ACL's %u is the device id from the certificate.
      assert "use_identity_as_username true" in device
      assert "cafile priv/pki/trust_bundle.pem" in device
    end

    test "substitutes the paths and the backend listener into mosquitto.conf" do
      out = Path.join(@tmp, "broker_paths")

      gen_config(out, [
        "--mosquitto-only",
        "--ca-file",
        "/tmp/example/ca.pem",
        "--cert-file",
        "/tmp/example/server_chain.pem",
        "--key-file",
        "/tmp/example/server_key.pem",
        "--password-file",
        "/tmp/example/passwd",
        "--backend-listener",
        "1884",
        "--persistence-dir",
        "/tmp/example/mosq-data",
        "--resource",
        @shadow
      ])

      settings = settings(Path.join(out, "mosquitto.conf"))
      assert "cafile /tmp/example/ca.pem" in settings
      assert "certfile /tmp/example/server_chain.pem" in settings
      assert "keyfile /tmp/example/server_key.pem" in settings
      assert "password_file /tmp/example/passwd" in settings
      assert "listener 1884" in settings
      assert "persistence_location /tmp/example/mosq-data/" in settings
    end
  end

  defp capture_io(fun), do: ExUnit.CaptureIO.capture_io(fun)
end
