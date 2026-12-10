defmodule SymphonyElixir.Infrastructure.HostsTlsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.HostsTls

  @moduletag :tmp_dir

  defp decode_pem(path), do: path |> File.read!() |> :public_key.pem_decode()

  defp certificate(path) do
    [{:Certificate, der, :not_encrypted}] = decode_pem(path)
    der
  end

  defp alt_names(der) do
    {:OTPCertificate, tbs, _algorithm, _signature} = :public_key.pkix_decode_cert(der, :otp)
    extensions = elem(tbs, 10)
    Enum.find_value(extensions, fn {:Extension, id, _critical, value} -> if id == {2, 5, 29, 17}, do: value end)
  end

  test "makes the authority once and a server certificate it signs for the names", %{tmp_dir: dir} do
    names = ["mac", "mac.local", "localhost", "127.0.0.1", "::1", "192.168.1.5"]
    assert {:ok, material} = HostsTls.ensure(dir, names)

    assert material.names == names
    assert material.ca_pem == File.read!(Path.join(dir, "ca.pem"))
    assert HostsTls.ca_pem(dir) == material.ca_pem
    ca = certificate(Path.join(dir, "ca.pem"))
    server = certificate(material.certfile)

    assert {:ok, _result} = :public_key.pkix_path_validation(ca, [server], [])

    assert alt_names(server) == [
             {:dNSName, ~c"mac"},
             {:dNSName, ~c"mac.local"},
             {:dNSName, ~c"localhost"},
             {:iPAddress, <<127, 0, 0, 1>>},
             {:iPAddress, <<0::120, 1>>},
             {:iPAddress, <<192, 168, 1, 5>>}
           ]

    assert [{:ECPrivateKey, _der, :not_encrypted}] = decode_pem(material.keyfile)

    for {file, mode} <- [{"ca-key.pem", 0o600}, {"server-key.pem", 0o600}, {"ca.pem", 0o644}, {"server.pem", 0o644}] do
      assert Bitwise.band(File.stat!(Path.join(dir, file)).mode, 0o777) == mode
    end

    assert Bitwise.band(File.stat!(dir).mode, 0o777) == 0o700

    # A second start keeps the authority hosts trust and signs a new server certificate with it.
    assert {:ok, again} = HostsTls.ensure(dir, ["other"])
    assert again.ca_pem == material.ca_pem
    renewed = certificate(again.certfile)
    assert renewed != server
    assert {:ok, _result} = :public_key.pkix_path_validation(ca, [renewed], [])
    assert alt_names(renewed) == [{:dNSName, ~c"other"}]
  end

  test "an authority valid past 2049 says so in GeneralizedTime, and still signs", %{tmp_dir: dir} do
    assert {:ok, material} = HostsTls.ensure(dir, ["mac"], ca_days: 40 * 365)
    {:OTPCertificate, tbs, _algorithm, _signature} = :public_key.pkix_decode_cert(certificate(Path.join(dir, "ca.pem")), :otp)
    assert {:Validity, {:utcTime, _from}, {:generalTime, _until}} = elem(tbs, 5)
    assert {:ok, _result} = :public_key.pkix_path_validation(certificate(Path.join(dir, "ca.pem")), [certificate(material.certfile)], [])
  end

  test "the fingerprint is the certificate's SHA-256, as browsers show it", %{tmp_dir: dir} do
    {:ok, %{ca_pem: ca_pem}} = HostsTls.ensure(dir, ["mac"])
    [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(ca_pem)
    expected = :sha256 |> :crypto.hash(der) |> Base.encode16() |> String.graphemes() |> Enum.chunk_every(2) |> Enum.map_join(":", &Enum.join/1)
    assert HostsTls.fingerprint(ca_pem) == expected
    assert HostsTls.fingerprint(ca_pem) =~ ~r/^([0-9A-F]{2}:){31}[0-9A-F]{2}$/
  end

  test "no names still makes a certificate", %{tmp_dir: dir} do
    assert {:ok, %{names: []}} = HostsTls.ensure(dir, [])
  end

  test "an authority it cannot read is refused, never replaced", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "ca.pem"), "not a certificate")
    File.write!(Path.join(dir, "ca-key.pem"), "not a key")

    assert {:error, {:unreadable_authority, ^dir, _reason}} = HostsTls.ensure(dir, ["mac"])
    assert File.read!(Path.join(dir, "ca.pem")) == "not a certificate"
  end

  test "no authority yet: no PEM", %{tmp_dir: dir} do
    assert HostsTls.ca_pem(dir) == nil
  end

  test "the folder that cannot be made is refused", %{tmp_dir: dir} do
    file = Path.join(dir, "file")
    File.write!(file, "")
    assert {:error, _reason} = HostsTls.ensure(Path.join(file, "tls"), ["mac"])
  end

  test "the machine's names: host name, .local, localhost and its addresses, link-local IPv6 left out" do
    interfaces =
      {:ok,
       [
         {~c"lo0", [flags: [:up, :loopback], addr: {127, 0, 0, 1}, addr: {0, 0, 0, 0, 0, 0, 0, 1}]},
         {~c"lo1", [flags: [:up, :loopback], addr: {0xFE80, 0, 0, 0, 0, 0, 0, 1}]},
         {~c"en0", [flags: [:up], addr: {192, 168, 1, 5}, addr: {0xFD00, 0, 0, 0, 0, 0, 0, 5}]},
         {~c"en1", [flags: [:up], addr: {192, 168, 1, 5}]}
       ]}

    assert HostsTls.machine_names(interfaces, "Mac.local\n") ==
             ["Mac", "Mac.local", "localhost", "127.0.0.1", "::1", "192.168.1.5", "fd00::5"]

    assert HostsTls.machine_names({:error, :enotsup}, "") == ["localhost", "127.0.0.1", "::1"]
    assert "localhost" in HostsTls.machine_names()
  end

  test "the folder is under the state root" do
    assert HostsTls.directory() == Path.join(SymphonyElixir.Paths.state_root(), "hosts-tls")
  end
end
