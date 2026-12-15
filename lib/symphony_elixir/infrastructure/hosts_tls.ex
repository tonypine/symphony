defmodule SymphonyElixir.Infrastructure.HostsTls do
  @moduledoc """
  Symphony's own certificate authority, and the server certificate it signs for the HTTPS listener
  hosts reach Symphony at (`SymphonyElixir.Infrastructure.HostsListener`), with no Tailscale and no
  public certificate.

  Both live in Symphony's state, under `<state root>/hosts-tls` (`directory/0`):

    * `ca.pem` and `ca-key.pem`: the authority, an ECDSA P-256 key and a self-signed certificate
      valid 20 years, made once, the first time it is needed, and kept: a host trusts it from its
      enrolment on (the user-data and the provisioning script write it beside the agent's address,
      `SymphonyElixir.Infrastructure.enrolment_user_data/2`), so it never changes under a host.
    * `server.pem` and `server-key.pem`: the listener's certificate, signed by the authority for this
      machine's names (`machine_names/0`: its host name, `<name>.local`, `localhost` and every
      address of its network interfaces), made again at every start (`ensure/2`), so an address the
      machine got since is named.

  The keys are readable by Symphony's user only. The authority's certificate is public: it is what
  an enrolment hands a host (`ca_pem/1`).
  """

  require Record

  for {name, record} <- [
        tbs_certificate: :OTPTBSCertificate,
        signature_algorithm: :SignatureAlgorithm,
        public_key_info: :OTPSubjectPublicKeyInfo,
        public_key_algorithm: :PublicKeyAlgorithm,
        validity: :Validity,
        extension: :Extension,
        basic_constraints: :BasicConstraints,
        ec_private_key: :ECPrivateKey,
        attribute: :AttributeTypeAndValue
      ] do
    Record.defrecordp(name, record, Record.extract(record, from_lib: "public_key/include/public_key.hrl"))
  end

  @typedoc "The listener's certificate and key files, the authority's PEM and the names the certificate holds."
  @type material :: %{certfile: Path.t(), keyfile: Path.t(), ca_pem: String.t(), names: [String.t()]}

  @curve {1, 2, 840, 10_045, 3, 1, 7}
  @ec_public_key {1, 2, 840, 10_045, 2, 1}
  @ecdsa_with_sha256 {1, 2, 840, 10_045, 4, 3, 2}
  @common_name {2, 5, 4, 3}
  @organization {2, 5, 4, 10}
  @basic_constraints {2, 5, 29, 19}
  @key_usage {2, 5, 29, 15}
  @extended_key_usage {2, 5, 29, 37}
  @subject_alt_name {2, 5, 29, 17}
  @server_auth {1, 3, 6, 1, 5, 5, 7, 3, 1}
  @ca_days 20 * 365
  # Under Apple's 398 days for a TLS server certificate; it is made again at every start anyway.
  @server_days 397

  @doc "Where the authority and the listener's certificate are kept: `<state root>/hosts-tls`."
  @spec directory(Path.t()) :: Path.t()
  def directory(root \\ SymphonyElixir.Paths.state_root()), do: Path.join(root, "hosts-tls")

  @doc """
  Makes the authority in `directory` when it has none, then signs a new server certificate for
  `names` (`machine_names/0` by default), as the moduledoc says. `opts`' `ca_days`: how long a new
  authority is valid (20 years by default).
  """
  @spec ensure(Path.t(), [String.t()], keyword()) :: {:ok, material()} | {:error, term()}
  def ensure(directory \\ directory(), names \\ machine_names(), opts \\ []) do
    with :ok <- File.mkdir_p(directory),
         :ok <- File.chmod(directory, 0o700),
         {:ok, ca_cert, ca_key} <- authority(directory, Keyword.get(opts, :ca_days, @ca_days)) do
      server_key = new_key()
      server_cert = sign(server_subject(names), server_key, ca_cert, ca_key, server_extensions(names), @server_days)
      certfile = Path.join(directory, "server.pem")
      keyfile = Path.join(directory, "server-key.pem")

      with :ok <- write(certfile, pem(:Certificate, server_cert), 0o644),
           :ok <- write(keyfile, pem(:ECPrivateKey, :public_key.der_encode(:ECPrivateKey, server_key)), 0o600) do
        {:ok, %{certfile: certfile, keyfile: keyfile, ca_pem: pem(:Certificate, ca_cert), names: names}}
      end
    end
  end

  @doc "The authority's certificate (PEM) kept in `directory`, or nil before it was made."
  @spec ca_pem(Path.t()) :: String.t() | nil
  def ca_pem(directory \\ directory()) do
    case File.read(Path.join(directory, "ca.pem")) do
      {:ok, pem} -> pem
      {:error, _reason} -> nil
    end
  end

  @doc """
  The SHA-256 of the certificate in `pem` (its DER), as browsers and `openssl x509 -fingerprint
  -sha256` show it: upper-case hex bytes joined by colons.
  """
  @spec fingerprint(String.t()) :: String.t()
  def fingerprint(pem) do
    [{:Certificate, der, :not_encrypted} | _rest] = :public_key.pem_decode(pem)

    :sha256
    |> :crypto.hash(der)
    |> Base.encode16()
    |> String.graphemes()
    |> Enum.chunk_every(2)
    |> Enum.map_join(":", &Enum.join/1)
  end

  @doc """
  The names this machine is reached at on its networks: its host name, `<host name>.local`,
  `localhost`, and every IPv4 and IPv6 address of its interfaces (loopback included, IPv6 link-local
  left out: no URL names one without its interface), in that order, without repeats. `interfaces` is `:inet.getifaddrs/0`'s answer; `hostname` the host name.
  """
  @spec machine_names({:ok, list()} | {:error, term()}, String.t()) :: [String.t()]
  def machine_names(interfaces \\ :inet.getifaddrs(), hostname \\ hostname()) do
    hostname = hostname |> String.trim() |> String.trim_trailing(".local")
    host_names = if hostname == "", do: [], else: [hostname, hostname <> ".local"]
    Enum.uniq(host_names ++ ["localhost"] ++ addresses(interfaces))
  end

  defp hostname do
    {:ok, name} = :inet.gethostname()
    List.to_string(name)
  end

  defp addresses({:ok, interfaces}) do
    for {_name, options} <- interfaces, {:addr, address} <- options, not link_local?(address), do: address |> :inet.ntoa() |> List.to_string()
  end

  defp addresses({:error, _reason}), do: ["127.0.0.1", "::1"]

  defp link_local?({first, _, _, _, _, _, _, _}), do: Bitwise.band(first, 0xFFC0) == 0xFE80
  defp link_local?(_ipv4), do: false

  # The authority kept in `directory`, made when there is none.
  defp authority(directory, ca_days) do
    cert_path = Path.join(directory, "ca.pem")
    key_path = Path.join(directory, "ca-key.pem")

    with {:ok, cert_pem} <- File.read(cert_path),
         {:ok, key_pem} <- File.read(key_path),
         [{:Certificate, cert, :not_encrypted}] <- :public_key.pem_decode(cert_pem),
         [{:ECPrivateKey, _der, :not_encrypted} = key_entry] <- :public_key.pem_decode(key_pem) do
      {:ok, cert, :public_key.pem_entry_decode(key_entry)}
    else
      {:error, :enoent} -> new_authority(cert_path, key_path, ca_days)
      other -> {:error, {:unreadable_authority, directory, other}}
    end
  end

  defp new_authority(cert_path, key_path, ca_days) do
    key = new_key()
    subject = name("Symphony hosts CA")

    extensions = [
      constraints(true, 0),
      extension(extnID: @key_usage, critical: true, extnValue: [:keyCertSign, :cRLSign, :digitalSignature])
    ]

    cert = sign(subject, key, nil, key, extensions, ca_days)

    with :ok <- write(key_path, pem(:ECPrivateKey, :public_key.der_encode(:ECPrivateKey, key)), 0o600),
         :ok <- write(cert_path, pem(:Certificate, cert), 0o644) do
      {:ok, cert, key}
    end
  end

  defp server_subject([first | _rest]), do: name(first)
  defp server_subject([]), do: name("Symphony")

  defp server_extensions(names) do
    [
      constraints(false, :asn1_NOVALUE),
      extension(extnID: @key_usage, critical: true, extnValue: [:digitalSignature]),
      extension(extnID: @extended_key_usage, critical: false, extnValue: [@server_auth]),
      extension(extnID: @subject_alt_name, critical: false, extnValue: Enum.map(names, &alt_name/1))
    ]
  end

  defp constraints(authority?, path_length) do
    value = basic_constraints(cA: authority?, pathLenConstraint: path_length)
    extension(extnID: @basic_constraints, critical: true, extnValue: value)
  end

  defp alt_name(name) do
    case :inet.parse_address(String.to_charlist(name)) do
      {:ok, {_, _, _, _} = ip} -> {:iPAddress, ip |> Tuple.to_list() |> :binary.list_to_bin()}
      {:ok, ip} -> {:iPAddress, for(part <- Tuple.to_list(ip), into: <<>>, do: <<part::16>>)}
      {:error, _not_an_address} -> {:dNSName, String.to_charlist(name)}
    end
  end

  # Signs `subject`'s certificate for `key` with `issuer_key`; `issuer_cert` nil signs it by itself.
  defp sign(subject, key, issuer_cert, issuer_key, extensions, days) do
    ec_private_key(parameters: parameters, publicKey: public_key) = key
    now = DateTime.utc_now()

    issuer =
      case issuer_cert do
        nil -> subject
        der -> der |> :public_key.pkix_decode_cert(:otp) |> elem(1) |> tbs_certificate(:subject)
      end

    tbs =
      tbs_certificate(
        version: :v3,
        serialNumber: :crypto.strong_rand_bytes(16) |> :binary.decode_unsigned() |> Bitwise.bor(1),
        signature: signature_algorithm(algorithm: @ecdsa_with_sha256, parameters: :asn1_NOVALUE),
        issuer: issuer,
        validity: validity(notBefore: time(DateTime.add(now, -1, :day)), notAfter: time(DateTime.add(now, days, :day))),
        subject: subject,
        subjectPublicKeyInfo:
          public_key_info(
            algorithm: public_key_algorithm(algorithm: @ec_public_key, parameters: parameters),
            subjectPublicKey: {:ECPoint, public_key}
          ),
        extensions: extensions
      )

    :public_key.pkix_sign(tbs, issuer_key)
  end

  defp new_key, do: :public_key.generate_key({:namedCurve, @curve})

  defp name(common_name) do
    {:rdnSequence,
     [
       [attribute(type: @organization, value: {:utf8String, "Symphony"})],
       [attribute(type: @common_name, value: {:utf8String, common_name})]
     ]}
  end

  # UTCTime up to 2049, GeneralizedTime from 2050 (RFC 5280 4.1.2.5).
  defp time(%DateTime{year: year} = at) when year < 2050, do: {:utcTime, Calendar.strftime(at, "%y%m%d%H%M%SZ") |> String.to_charlist()}
  defp time(at), do: {:generalTime, Calendar.strftime(at, "%Y%m%d%H%M%SZ") |> String.to_charlist()}

  defp pem(type, der), do: :public_key.pem_encode([{type, der, :not_encrypted}])

  defp write(path, content, mode) do
    temporary = path <> ".tmp"

    with :ok <- File.write(temporary, content),
         :ok <- File.chmod(temporary, mode) do
      File.rename(temporary, path)
    end
  end
end
