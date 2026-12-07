defmodule Mix.Tasks.Soot.Broker.PushEmqxTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.Soot.Broker.PushEmqx

  @tmp Path.join(System.tmp_dir!(), "soot_broker_push_emqx_test")
  @rules ~s|{allow, all, publish, ["tenants/${username}/devices/${clientid}/up"]}.\n{deny, all}.\n|

  setup do
    File.rm_rf!(@tmp)
    File.mkdir_p!(@tmp)

    env =
      for name <- ~w(EMQX_API_URL EMQX_API_KEY EMQX_API_SECRET), do: {name, System.get_env(name)}

    Enum.each(env, fn {name, _} -> System.delete_env(name) end)

    on_exit(fn ->
      File.rm_rf!(@tmp)

      Enum.each(env, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    path = Path.join(@tmp, "emqx_acl.conf")
    File.write!(path, @rules)
    {:ok, rules: path}
  end

  # One-request HTTP server standing in for the EMQX REST API: answers
  # every request with `status` and reports what it received.
  defp fake_emqx(statuses) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    test = self()

    spawn_link(fn ->
      Enum.each(statuses, fn status ->
        {:ok, socket} = :gen_tcp.accept(listen, 5_000)
        send(test, {:emqx_request, read_request(socket, "")})

        :gen_tcp.send(
          socket,
          "HTTP/1.1 #{status} X\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}"
        )

        :gen_tcp.close(socket)
      end)
    end)

    "http://127.0.0.1:#{port}"
  end

  defp read_request(socket, acc) do
    {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
    acc = acc <> data

    with [head, body] <- String.split(acc, "\r\n\r\n", parts: 2),
         [_, length] <- Regex.run(~r/content-length: (\d+)/i, head),
         true <- byte_size(body) >= String.to_integer(length) do
      acc
    else
      _ -> read_request(socket, acc)
    end
  end

  describe "pushing" do
    test "replaces the broker's file authorization source with the rules", %{rules: rules} do
      url = fake_emqx([204])

      output =
        capture_io(fn ->
          PushEmqx.run(["--in", rules, "--url", url, "--api-key", "k", "--api-secret", "s"])
        end)

      assert output =~ "file authorization source updated"

      assert_received {:emqx_request, request}
      assert request =~ "PUT /api/v5/authorization/sources/file HTTP/1.1"
      assert request =~ "Basic " <> Base.encode64("k:s")

      [_, body] = String.split(request, "\r\n\r\n", parts: 2)
      assert %{"type" => "file", "enable" => true, "rules" => @rules} = Jason.decode!(body)
    end

    test "creates the file source when the broker has none", %{rules: rules} do
      url = fake_emqx([404, 201])

      output =
        capture_io(fn ->
          PushEmqx.run(["--in", rules, "--url", url, "--api-key", "k", "--api-secret", "s"])
        end)

      assert output =~ "file authorization source created"

      assert_received {:emqx_request, "PUT /api/v5/authorization/sources/file" <> _}
      assert_received {:emqx_request, "POST /api/v5/authorization/sources HTTP/1.1" <> _}
    end

    test "raises with the broker's answer when the rules are rejected", %{rules: rules} do
      url = fake_emqx([400])

      assert_raise Mix.Error, ~r/EMQX rejected .* \(status 400\)/, fn ->
        PushEmqx.run(["--in", rules, "--url", url, "--api-key", "k", "--api-secret", "s"])
      end
    end

    test "raises when the broker cannot be reached", %{rules: rules} do
      {:ok, listen} = :gen_tcp.listen(0, [])
      {:ok, port} = :inet.port(listen)
      :gen_tcp.close(listen)

      assert_raise Mix.Error, ~r/Could not reach EMQX/, fn ->
        PushEmqx.run([
          "--in",
          rules,
          "--url",
          "http://127.0.0.1:#{port}",
          "--api-key",
          "k",
          "--api-secret",
          "s"
        ])
      end
    end

    test "reads URL and credentials from the environment", %{rules: rules} do
      System.put_env("EMQX_API_URL", fake_emqx([204]))
      System.put_env("EMQX_API_KEY", "envkey")
      System.put_env("EMQX_API_SECRET", "envsecret")

      capture_io(fn -> PushEmqx.run(["--in", rules]) end)

      assert_received {:emqx_request, request}
      assert request =~ "Basic " <> Base.encode64("envkey:envsecret")
    end
  end

  describe "argument validation" do
    test "requires an API key and secret", %{rules: rules} do
      assert_raise Mix.Error, ~r/missing --api-key/, fn ->
        PushEmqx.run(["--in", rules, "--api-secret", "s"])
      end

      assert_raise Mix.Error, ~r/missing --api-secret/, fn ->
        PushEmqx.run(["--in", rules, "--api-key", "k"])
      end
    end

    test "raises when the rules file does not exist" do
      assert_raise Mix.Error, ~r/Cannot read .*missing\.conf.*soot\.broker\.gen_config/s, fn ->
        PushEmqx.run(["--in", Path.join(@tmp, "missing.conf"), "--dry-run"])
      end
    end

    test "rejects unknown options", %{rules: rules} do
      assert_raise OptionParser.ParseError, fn ->
        PushEmqx.run(["--in", rules, "--bogus"])
      end
    end
  end

  describe "dry run" do
    test "prints the request and needs no credentials or broker", %{rules: rules} do
      output = capture_io(fn -> PushEmqx.run(["--in", rules, "--dry-run"]) end)

      assert output =~ "DRY RUN"
      assert output =~ "PUT /api/v5/authorization/sources/file"
      assert output =~ "#{byte_size(@rules)} bytes"
    end
  end
end
