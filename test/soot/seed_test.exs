defmodule Mix.Tasks.Soot.SeedTest do
  # Runs the seed against the libraries' in-memory resources.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.Soot.Seed

  @tmp Path.join(System.tmp_dir!(), "soot_seed_test")

  setup do
    File.rm_rf!(@tmp)
    on_exit(fn -> File.rm_rf!(@tmp) end)

    # Each test gets its own tenant slug and CA name: the ETS tables
    # outlive a test.
    run = System.unique_integer([:positive])
    {:ok, slug: "seed-#{run}", ca_name: "intermediate-#{run}", run: run}
  end

  defp create_ca!(%{ca_name: name, run: run}) do
    admin = AshPki.Actors.admin()

    {:ok, root} =
      AshPki.CertificateAuthority.create_root("root-#{run}", "/CN=seed test root #{run}", %{},
        actor: admin
      )

    {:ok, intermediate} =
      AshPki.CertificateAuthority.create_intermediate(
        name,
        root.id,
        "/CN=seed test intermediate #{run}",
        %{},
        actor: admin
      )

    intermediate
  end

  defp seed(ctx, extra) do
    capture_io(fn ->
      Seed.run(["--tenant-slug", ctx.slug, "--issuing-ca", ctx.ca_name, "--out", @tmp] ++ extra)
    end)
  end

  defp seed_actor, do: [actor: SootCore.Actors.system(:seed)]

  test "creates the tenant, linked to the issuing CA, and the admin user", ctx do
    ca = create_ca!(ctx)
    output = seed(ctx, ["--admin-email", "ops-#{ctx.run}@example.com"])

    assert {:ok, tenant} = SootCore.Tenant.get_by_slug(ctx.slug, seed_actor())
    assert tenant.issuing_ca_id == ca.id

    assert {:ok, [user]} =
             Soot.Accounts.User
             |> Ash.Query.filter_input(%{email: "ops-#{ctx.run}@example.com"})
             |> Ash.read(seed_actor())

    assert user.role == :admin
    assert user.tenant_id == tenant.id
    assert output =~ "Soot seed complete."
    refute File.exists?(@tmp)
  end

  test "publishes a first revocation list for the issuing CA, once", ctx do
    ca = create_ca!(ctx)
    publisher = [actor: AshPki.Actors.system(:crl_publisher)]

    assert seed(ctx, []) =~ "create  Revocation list of '#{ctx.ca_name}'"
    assert {:ok, %{sequence: sequence}} = AshPki.RevocationList.current_for_ca(ca.id, publisher)

    assert seed(ctx, []) =~ "exists  Revocation list of '#{ctx.ca_name}'"
    assert {:ok, %{sequence: ^sequence}} = AshPki.RevocationList.current_for_ca(ca.id, publisher)
  end

  test "without a CA the tenant is created and the summary says devices cannot enroll", ctx do
    output = seed(ctx, [])

    assert {:ok, %{issuing_ca_id: nil}} = SootCore.Tenant.get_by_slug(ctx.slug, seed_actor())
    assert output =~ "no issuing CA"
  end

  test "--demo leaves every device ready to enroll", ctx do
    ca = create_ca!(ctx)
    seed(ctx, ["--demo", "--batch-size", "2"])

    {:ok, tenant} = SootCore.Tenant.get_by_slug(ctx.slug, seed_actor())
    {:ok, devices} = SootCore.Device.for_tenant(tenant.id, seed_actor())

    assert devices |> Enum.map(& &1.serial) |> Enum.sort() == ["DEMO-0001", "DEMO-0002"]

    # bootstrap keys and tokens: the directory is kept out of git
    assert File.read!(Path.join(@tmp, ".gitignore")) =~ ~r/^\*$/m

    for device <- devices do
      assert device.state == :bootstrapped
      dir = Path.join(@tmp, device.serial)

      # The certificate on disk is the one on file for the device and
      # was issued by the tenant's CA for the key next to it.
      cert_pem = File.read!(Path.join(dir, "bootstrap.cert.pem"))

      {:ok, cert_row} =
        Ash.get(AshPki.Certificate, device.bootstrap_certificate_id,
          actor: AshPki.Actors.system(:issuer)
        )

      assert String.trim(cert_row.certificate_pem) == String.trim(cert_pem)
      assert cert_row.issuer_id == ca.id

      cert = X509.Certificate.from_pem!(cert_pem)
      key = dir |> Path.join("bootstrap.key.pem") |> File.read!() |> X509.PrivateKey.from_pem!()
      assert X509.Certificate.public_key(cert) == X509.PublicKey.derive(key)

      # The token on disk resolves to this device and is unused.
      token = File.read!(Path.join(dir, "enrollment_token"))

      assert {:ok, %{device_id: device_id, used_at: nil}} =
               SootCore.EnrollmentToken.find_active(token,
                 actor: SootCore.Actors.system(:enroller)
               )

      assert device_id == device.id

      assert {:ok, %{desired: %{"identify" => false}}} =
               SootCore.DeviceShadow.for_device(device.id, seed_actor())
    end
  end

  test "--demo is safe to run twice and does not reissue enrollment material", ctx do
    create_ca!(ctx)
    seed(ctx, ["--demo", "--batch-size", "1"])
    token = File.read!(Path.join([@tmp, "DEMO-0001", "enrollment_token"]))

    output = seed(ctx, ["--demo", "--batch-size", "1"])

    assert output =~ "exists  Tenant"
    assert output =~ "skip    Device DEMO-0001 is bootstrapped"
    assert File.read!(Path.join([@tmp, "DEMO-0001", "enrollment_token"])) == token

    {:ok, tenant} = SootCore.Tenant.get_by_slug(ctx.slug, seed_actor())
    assert {:ok, [_one]} = SootCore.Device.for_tenant(tenant.id, seed_actor())
  end

  test "--demo refuses to run without the issuing CA", ctx do
    assert_raise Mix.Error, ~r/mix ash_pki.init/, fn -> seed(ctx, ["--demo"]) end

    # The test resources are in memory, which the message names as the cause.
    error = assert_raise Mix.Error, fn -> seed(ctx, ["--demo"]) end
    assert error.message =~ inspect(AshPki.certificate_authority())
    assert error.message =~ "in memory"
    assert error.message =~ "mix soot.install --yes"
    assert {:error, _} = SootCore.Tenant.get_by_slug(ctx.slug, seed_actor())
  end

  test "--demo refuses a tenant that was created without the issuing CA", ctx do
    seed(ctx, [])
    create_ca!(ctx)

    assert_raise Mix.Error, ~r/issuing CA is set when it is created/, fn ->
      seed(ctx, ["--demo"])
    end
  end

  test "rejects unknown options", ctx do
    assert_raise OptionParser.ParseError, fn -> seed(ctx, ["--simulator"]) end
  end
end
