defmodule SymphonyElixir.InfrastructureTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{AgentEnv, Infrastructure}

  alias SymphonyElixir.Infrastructure.{
    ClaudeLogin,
    DomainProvider,
    DomainProviderAccount,
    Entity,
    Environment,
    EnvironmentRevision,
    Host,
    HostManifest,
    HostReport,
    HostsListener,
    HostsTls,
    Provider,
    ProviderAccount,
    Secret,
    Seed,
    Store
  }

  alias SymphonyElixir.Infrastructure.Drivers.Driver
  alias SymphonyElixir.Infrastructure.Secrets.MemoryKey
  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault

  @entities [
    Provider,
    ProviderAccount,
    DomainProvider,
    DomainProviderAccount,
    Host,
    Environment,
    EnvironmentRevision,
    HostManifest,
    HostReport,
    Secret
  ]
  @magalu_key "mgc-key-7f3a9c"
  @cloudflare_token "cf-token-2b81d"
  # The drivers' recorded answers (`SymphonyElixir.Infrastructure.Drivers.*`): no test reaches a
  # provider.
  @fixtures Path.expand("../support/fixtures/infrastructure/drivers", __DIR__)

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    providers_answer(:accept)
    :ok
  end

  defp fixture(path), do: @fixtures |> Path.join(path) |> File.read!() |> Jason.decode!()

  # Every provider answers each check from its driver's fixture: `:accept`, `:refuse` (401) or
  # `:unreachable`.
  defp providers_answer(:unreachable), do: Req.Test.stub(Driver, &Req.Test.transport_error(&1, :timeout))

  defp providers_answer(answer) do
    Req.Test.stub(Driver, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      # Cloudflare's permission probes (an empty write) are invalid, as for a token that may write.
      {status, body} =
        if conn.method == "POST" and conn.host == "api.cloudflare.com" and answer == :accept,
          do: {400, %{"success" => false}},
          else: provider_answer(answer, conn.host, conn.request_path, conn.query_params["page"])

      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)
  end

  defp provider_answer(:accept, "api.magalu.cloud", _path, _page), do: {200, fixture("magalu/availability_zones_ok.json")}
  defp provider_answer(:accept, "api.cloudflare.com", "/client/v4/user/tokens/verify", _page), do: {200, fixture("cloudflare/verify_ok.json")}
  defp provider_answer(:accept, "api.cloudflare.com", "/client/v4/zones", page), do: {200, fixture("cloudflare/zones_page_#{page}.json")}
  defp provider_answer(:accept, "api.tailscale.com", "/api/v2/oauth/token", _page), do: {200, %{"access_token" => "ts-access"}}
  defp provider_answer(:accept, "api.tailscale.com", "/api/v2/tailnet/-/keys", _page), do: {200, %{"id" => "k1", "key" => "tskey-auth-marker"}}
  defp provider_answer(:refuse_keys, "api.tailscale.com", "/api/v2/oauth/token", _page), do: {200, %{"access_token" => "ts-access"}}
  defp provider_answer(:refuse_keys, "api.tailscale.com", "/api/v2/tailnet/-/keys", _page), do: {403, %{"message" => "missing scope"}}
  defp provider_answer(:refuse, "api.magalu.cloud", _path, _page), do: {401, fixture("magalu/refused.json")}
  defp provider_answer(:refuse, "api.cloudflare.com", _path, _page), do: {401, fixture("cloudflare/verify_refused.json")}

  defp magalu_account! do
    attrs = %{name: "Magalu · main", default_region: "br-se1", credentials: %{api_key: @magalu_key}}
    {:ok, account} = Infrastructure.add_provider_account("prv_magalu", attrs)
    account
  end

  defp cloudflare_account! do
    {:ok, account} =
      Infrastructure.add_domain_provider_account("dpv_cloudflare", %{"name" => "Cloudflare · tonypine", "credentials" => %{"api_token" => @cloudflare_token}, "zones" => ["mayor.com.br"]})

    account
  end

  defp owned_host!(name \\ "windows-vm") do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: name, agent_version: "0.1.4"})
    host
  end

  defp read(fun), do: Store.read(fun)

  # Every value the app's secret store holds, read from its file with the tests' key.
  defp decrypted_store do
    {:ok, key} = MemoryKey.fetch_key([])
    <<"SYMSEC1", iv::binary-size(12), tag::binary-size(16), ciphertext::binary>> = File.read!(Vault.default_file())
    :aes_256_gcm |> :crypto.crypto_one_time_aead(key, iv, ciphertext, "symphony-infrastructure-secrets-v1", tag, false) |> :erlang.binary_to_term()
  end

  # A table that refuses writes, so the transaction writing to it fails; given back on exit.
  defp read_only!(entity) do
    on_exit(fn -> :mnesia.change_table_access_mode(entity.table(), :read_write) end)
    {:atomic, :ok} = :mnesia.change_table_access_mode(entity.table(), :read_only)
  end

  defp read_write!(entities), do: Enum.each(entities, &({:atomic, :ok} = :mnesia.change_table_access_mode(&1.table(), :read_write)))

  defp event_types, do: Enum.map(Infrastructure.events(), & &1.type)

  describe "the seed" do
    test "the providers and domain providers are the rows of section 3.2, with their credential fields, regions, sizes and prices" do
      providers = Infrastructure.list_providers()

      assert providers |> Enum.map(&{&1.id, &1.name, &1.driver, &1.role}) |> Enum.sort() == [
               {"prv_locaweb", "Locaweb Cloud", "cloudstack", "host"},
               {"prv_magalu", "Magalu Cloud", "magalu", "host"},
               {"prv_owned", "Owned", "none", "host"},
               {"prv_tailscale", "Tailscale", "tailscale", "network"}
             ]

      magalu = Enum.find(providers, &(&1.id == "prv_magalu"))
      assert magalu.credential_fields == [%{"name" => "api_key", "secret" => true}]
      assert magalu.regions == ["br-se1", "br-ne1"]
      assert magalu.sizes == [%{"id" => "cloud-bs1.small", "vcpu" => 2, "ram_gb" => 4, "disk_gb" => 50, "price_brl_per_month" => 103.0}]
      assert magalu.prices_as_of == "2026-12-03"

      locaweb = Enum.find(providers, &(&1.id == "prv_locaweb"))
      assert locaweb.credential_fields == [%{"name" => "api_key", "secret" => true}, %{"name" => "secret_key", "secret" => true}]
      assert locaweb.regions == ["sao-paulo"]

      owned = Enum.find(providers, &(&1.id == "prv_owned"))
      assert {owned.credential_fields, owned.regions, owned.sizes} == {[], [], []}

      tailscale = Enum.find(providers, &(&1.id == "prv_tailscale"))
      assert tailscale.credential_fields == [%{"name" => "oauth_client_id", "secret" => false}, %{"name" => "oauth_client_secret", "secret" => true}]
      assert {tailscale.api_url, tailscale.regions, tailscale.sizes} == {"https://api.tailscale.com", [], []}

      assert [%{id: "dpv_cloudflare", name: "Cloudflare", driver: "cloudflare", credential_fields: [%{"name" => "api_token", "secret" => true}]}] =
               Infrastructure.list_domain_providers()

      assert %{provider_id: "prv_owned", name: "Owned", credential_secret_id: nil} = read(fn -> Store.get(ProviderAccount, "pac_owned") end)
    end

    test "the seed is data from its file, written once: a repeat changes nothing" do
      assert Seed.rows()["providers"] |> Enum.map(& &1["id"]) == ["prv_magalu", "prv_locaweb", "prv_owned", "prv_tailscale"]
      before = Infrastructure.list_providers()

      {:ok, :ok, []} = Store.write(fn -> {:ok, Seed.write(DateTime.add(DateTime.utc_now(), 60)), []} end)

      assert Infrastructure.list_providers() == before
    end

    test "the store seeds them when it starts" do
      for entity <- [Provider, DomainProvider, ProviderAccount], do: {:atomic, :ok} = :mnesia.clear_table(entity.table())
      assert Infrastructure.list_providers() == []

      restart_run_store()

      assert Infrastructure.list_providers() |> Enum.map(& &1.id) |> Enum.sort() == ["prv_locaweb", "prv_magalu", "prv_owned", "prv_tailscale"]
      assert [%{id: "dpv_cloudflare"}] = Infrastructure.list_domain_providers()
    end
  end

  describe "records" do
    test "every record carries id, created_at and updated_at" do
      host = owned_host!()
      account = magalu_account!()
      {:ok, revision} = Infrastructure.save_environment("mayor-profile", "staging", %{host_id: host.id, services: %{site: %{size: "s"}}})

      records =
        read(fn -> Enum.flat_map(@entities, &Store.all/1) end)

      assert Enum.any?(records, &(&1.id == account.id)) and Enum.any?(records, &(&1.id == revision.id))

      for record <- records do
        assert is_binary(record.id) and is_binary(record.created_at) and is_binary(record.updated_at), inspect(record)
      end

      for entity <- @entities do
        assert entity.table() in :mnesia.system_info(:tables)
        assert entity |> Entity.new(%{}, DateTime.utc_now()) |> Map.keys() |> Enum.sort() == Enum.sort(entity.fields() ++ Entity.stamps())
        assert entity.append_only?() == entity in [EnvironmentRevision, HostReport]
      end

      assert Entity.data(%{at: ~U[2026-12-03 06:12:40Z], list: [%{a: 1}]}) == %{"at" => ~U[2026-12-03 06:12:40Z], "list" => [%{"a" => 1}]}
      assert String.starts_with?(account.id, "pac_") and String.starts_with?(host.id, "hst_") and String.starts_with?(revision.id, "enr_")
    end

    test "an environment revision or a host report cannot be changed once written" do
      host = owned_host!()
      {:ok, revision} = Infrastructure.save_environment("mayor-profile", "staging", %{host_id: host.id})
      now = DateTime.utc_now()
      report = Entity.new(HostReport, %{host_id: host.id, status: "live", services: %{site: "healthy"}}, now)
      {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(HostReport, report), []} end)

      for {entity, id} <- [{EnvironmentRevision, revision.id}, {HostReport, report.id}] do
        table = entity.table()
        assert {:error, {:append_only, ^table}} = Store.write(fn -> Store.update(entity, id, %{status: "changed"}, now) end)
        assert {:error, {:append_only, ^table}} = Store.write(fn -> Store.delete(entity, id) end)
        assert {:error, {:exists, ^id}} = Store.write(fn -> Store.insert(entity, read(fn -> Store.get(entity, id) end)) end)
      end

      assert read(fn -> Store.get(HostReport, report.id) end) == report
      assert read(fn -> Store.get(EnvironmentRevision, revision.id) end) == revision
    end

    test "a mutable record changes, keeping its id and created_at; an id the table lacks is refused" do
      host = owned_host!()
      later = DateTime.add(DateTime.utc_now(), 5)
      {:ok, updated, []} = Store.write(fn -> with {:ok, host} <- Store.update(Host, host.id, %{agent_version: "0.2.0", id: "other"}, later), do: {:ok, host, []} end)
      assert {updated.id, updated.created_at, updated.agent_version} == {host.id, host.created_at, "0.2.0"}
      assert updated.updated_at == DateTime.to_iso8601(later)
      assert {:error, {:not_found, "hst_none"}} = Store.write(fn -> Store.update(Host, "hst_none", %{}, later) end)
    end
  end

  describe "accounts" do
    test "adding an account keeps its credential in the secret store and only the secret's id in the record" do
      account = magalu_account!()

      assert %{provider_id: "prv_magalu", name: "Magalu · main", default_region: "br-se1"} = account
      assert {account.credential_check, account.credential_check_reason} == {"ok", nil}
      assert {:ok, %{"api_key" => @magalu_key}} = Vault.fetch(account.credential_secret_id)
      assert read(fn -> Store.get(ProviderAccount, account.id) end) == account

      assert %{kind: "provider_credential", owner_id: owner} = read(fn -> Store.get(Secret, account.credential_secret_id) end)
      assert owner == account.id

      domain = cloudflare_account!()
      assert %{domain_provider_id: "dpv_cloudflare", zones: ["cycle.app", "mayor.com.br"], credential_check: "ok"} = domain
      assert {:ok, %{"api_token" => @cloudflare_token}} = Vault.fetch(domain.credential_secret_id)

      assert event_types() == [
               "infrastructure.secret_put",
               "infrastructure.provider_account_added",
               "infrastructure.provider_account_checked",
               "infrastructure.secret_put",
               "infrastructure.domain_provider_account_added",
               "infrastructure.domain_provider_account_checked"
             ]
    end

    test "an account at a provider with no credential fields holds no secret, and its check is ok" do
      assert {:ok, lab} = Infrastructure.add_provider_account("prv_owned", %{name: "Lab"})
      assert %{credential_secret_id: nil, provider_id: "prv_owned", credential_check: "ok"} = lab
    end

    test "an account is refused for an unknown provider, a missing name, a missing or unknown credential field" do
      assert {:error, {:unknown_provider, "prv_none"}} = Infrastructure.add_provider_account("prv_none", %{name: "x"})
      assert {:error, {:unknown_provider, "dpv_none"}} = Infrastructure.add_domain_provider_account("dpv_none", %{name: "x"})
      assert {:error, :missing_name} = Infrastructure.add_provider_account("prv_magalu", %{name: " ", credentials: %{api_key: "k"}})

      assert {:error, {:missing_credential_fields, ["secret_key"]}} =
               Infrastructure.add_provider_account("prv_locaweb", %{name: "L", credentials: %{api_key: "k", secret_key: ""}})

      assert {:error, {:unknown_credential_fields, ["region"]}} =
               Infrastructure.add_provider_account("prv_magalu", %{name: "M", credentials: %{api_key: "k", region: "x"}})

      assert {:error, :invalid_credentials} = Infrastructure.add_provider_account("prv_magalu", %{name: "M", credentials: "k"})
      assert Infrastructure.events() == []
    end

    test "removing an account removes its credential; one a host or an environment uses is refused" do
      account = magalu_account!()
      assert {:ok, ^account} = Infrastructure.remove_provider_account(account.id)
      assert {:error, :not_found} = Vault.fetch(account.credential_secret_id)
      assert read(fn -> {Store.get(ProviderAccount, account.id), Store.get(Secret, account.credential_secret_id)} end) == {nil, nil}
      assert {:error, {:not_found, "pac_none"}} = Infrastructure.remove_provider_account("pac_none")

      host = owned_host!()
      assert {:error, {:account_in_use, ["windows-vm"]} = in_use} = Infrastructure.remove_provider_account("pac_owned")
      assert Infrastructure.refusal_message(in_use) == "windows-vm still uses this account."

      domain = cloudflare_account!()
      {:ok, _revision} = Infrastructure.save_environment("mayor-profile", "production", %{host_id: host.id, domain: %{name: "mayor.com.br", domain_provider_account_id: domain.id}})
      assert {:error, {:account_in_use, ["mayor-profile production"]}} = Infrastructure.remove_domain_provider_account(domain.id)

      {:ok, _revision} = Infrastructure.save_environment("mayor-profile", "production", %{host_id: host.id})
      assert {:ok, %{id: removed}} = Infrastructure.remove_domain_provider_account(domain.id)
      assert removed == domain.id

      assert "infrastructure.provider_account_removed" in event_types()
      assert "infrastructure.domain_provider_account_removed" in event_types()
    end

    test "removing an account with no credential removes only its record" do
      {:ok, lab} = Infrastructure.add_provider_account("prv_owned", %{name: "Lab"})
      assert {:ok, %{credential_secret_id: nil}} = Infrastructure.remove_provider_account(lab.id)
    end
  end

  describe "credential checks" do
    test "adding an account checks its credential first, and an account the provider refuses is still kept, refused" do
      providers_answer(:refuse)
      before = DateTime.utc_now()

      {:ok, magalu} = Infrastructure.add_provider_account("prv_magalu", %{name: "Magalu · main", credentials: %{api_key: @magalu_key}})
      assert %{credential_check: "refused", credential_check_reason: "The API key was refused (401)."} = magalu
      {:ok, checked_at, 0} = DateTime.from_iso8601(magalu.credential_checked_at)
      assert DateTime.compare(checked_at, DateTime.truncate(before, :second)) != :lt
      assert read(fn -> Store.get(ProviderAccount, magalu.id) end) == magalu
      assert {:ok, %{"api_key" => @magalu_key}} = Vault.fetch(magalu.credential_secret_id)

      # Locaweb's row names no API address yet: refused before any request.
      {:ok, locaweb} = Infrastructure.add_provider_account("prv_locaweb", %{name: "Locaweb · tonypine", credentials: %{api_key: "k", secret_key: "s"}})
      assert {locaweb.credential_check, locaweb.credential_check_reason} == {"refused", "The provider has no API address."}

      cloudflare = %{name: "Cloudflare", credentials: %{api_token: @cloudflare_token}, zones: ["mayor.com.br"]}
      {:ok, domain} = Infrastructure.add_domain_provider_account("dpv_cloudflare", cloudflare)
      assert {domain.credential_check, domain.credential_check_reason, domain.zones} == {"refused", "The API token was refused (401).", ["mayor.com.br"]}
    end

    test "an add that requires an accepted check keeps nothing when the provider refuses, and keeps the account when it accepts" do
      providers_answer(:refuse)
      before = {Infrastructure.list_provider_accounts(), Infrastructure.list_domain_provider_accounts(), read(fn -> Store.all(Secret) end)}
      events = Infrastructure.events()

      attrs = %{name: "Magalu · main", credentials: %{api_key: @magalu_key}, require_accepted_check: true}
      assert {:error, {:credential_refused, "The API key was refused (401)."} = refused} = Infrastructure.add_provider_account("prv_magalu", attrs)
      assert Infrastructure.refusal_message(refused) == "The API key was refused (401)."

      domain = %{"name" => "Cloudflare", "credentials" => %{"api_token" => @cloudflare_token}, "require_accepted_check" => true}
      assert {:error, {:credential_refused, "The API token was refused (401)."}} = Infrastructure.add_domain_provider_account("dpv_cloudflare", domain)

      assert {Infrastructure.list_provider_accounts(), Infrastructure.list_domain_provider_accounts(), read(fn -> Store.all(Secret) end)} == before
      assert Infrastructure.events() == events

      providers_answer(:accept)
      assert {:ok, %{credential_check: "ok"} = account} = Infrastructure.add_provider_account("prv_magalu", attrs)
      refute Map.has_key?(account, :require_accepted_check)
    end

    test "refusal_message words a refused credential and an account in use, and any other refusal plainly with its cause" do
      assert Infrastructure.refusal_message({:credential_refused, "The provider could not be reached."}) == "The provider could not be reached."
      assert Infrastructure.refusal_message({:account_in_use, ["br-se1-a", "sp-a"]}) == "br-se1-a, sp-a still use this account."
      assert Infrastructure.refusal_message({:account_in_use, []}) == "Symphony couldn't do that: {:account_in_use, []}"
      assert Infrastructure.refusal_message({:credential_refused, nil}) == "Symphony couldn't do that: {:credential_refused, nil}"
      assert Infrastructure.refusal_message(:not_yet) == "Symphony can't do that yet."
      assert Infrastructure.refusal_message({:something_new, %{detail: 1}}) == "Symphony couldn't do that: {:something_new, %{detail: 1}}"
      # A long cause is cut to its first 300 characters.
      long = Infrastructure.refusal_message({:something_new, String.duplicate("x", 1_000)})
      assert String.length(long) == String.length("Symphony couldn't do that: ") + 300
      assert Infrastructure.refusal_message(:no_machine_facts) =~ "has not said what it has"
      assert Infrastructure.refusal_message(:expired) =~ "expired"
      assert Infrastructure.refusal_message(:used) =~ "already used"
      assert Infrastructure.refusal_message(:unknown) == "Symphony knows no such code."
      assert Infrastructure.refusal_message(:too_many_attempts) =~ "Too many wrong codes"
    end

    test "a caller cannot set the check's result: the driver's is kept" do
      providers_answer(:refuse)
      attrs = %{name: "M", credentials: %{api_key: "k"}, credential_check: "ok", credential_check_reason: nil}
      assert {:ok, %{credential_check: "refused"}} = Infrastructure.add_provider_account("prv_magalu", attrs)
    end

    test "checking an account again stores the new result, its reason and when it was checked" do
      account = magalu_account!()
      providers_answer(:refuse)

      assert {:ok, refused} = Infrastructure.check_provider_account(account.id)
      assert %{credential_check: "refused", credential_check_reason: "The API key was refused (401).", credential_secret_id: secret_id} = refused
      assert secret_id == account.credential_secret_id
      assert read(fn -> Store.get(ProviderAccount, account.id) end) == refused
      assert refused.credential_checked_at >= account.credential_checked_at

      providers_answer(:accept)
      assert {:ok, %{credential_check: "ok", credential_check_reason: nil}} = Infrastructure.check_provider_account(account.id)

      providers_answer(:unreachable)

      assert {:ok, %{credential_check: "refused", credential_check_reason: "Magalu Cloud gave no answer in 15 seconds when asked to list its availability zones."}} =
               Infrastructure.check_provider_account(account.id)

      assert {:ok, %{credential_check: "ok"}} = Infrastructure.check_provider_account("pac_owned")
    end

    test "a Cloudflare account that passes stores the zones it sees; a refused one keeps its zones" do
      providers_answer(:refuse)
      cloudflare = %{name: "Cloudflare", credentials: %{api_token: @cloudflare_token}, zones: ["old.example"]}
      {:ok, domain} = Infrastructure.add_domain_provider_account("dpv_cloudflare", cloudflare)

      providers_answer(:accept)
      assert {:ok, %{credential_check: "ok", zones: ["cycle.app", "mayor.com.br"]}} = Infrastructure.check_domain_provider_account(domain.id)

      providers_answer(:refuse)
      assert {:ok, %{credential_check: "refused", zones: ["cycle.app", "mayor.com.br"]}} = Infrastructure.check_domain_provider_account(domain.id)
    end

    test "each check is an infrastructure event naming the account, the result, the reason and the time, never the credential" do
      account = magalu_account!()
      domain = cloudflare_account!()
      providers_answer(:refuse)
      {:ok, refused} = Infrastructure.check_provider_account(account.id)
      {:ok, domain_refused} = Infrastructure.check_domain_provider_account(domain.id)

      checks = Enum.filter(Infrastructure.events(), &String.ends_with?(&1.type, "_checked"))
      assert Enum.map(checks, & &1.issue_id) |> Enum.uniq() == ["infrastructure"]

      assert Enum.map(checks, &{&1.type, &1.payload}) == [
               {"infrastructure.provider_account_checked", %{account_id: account.id, provider_id: "prv_magalu", name: "Magalu · main", result: "ok", checked_at: account.credential_checked_at}},
               {"infrastructure.domain_provider_account_checked",
                %{
                  account_id: domain.id,
                  domain_provider_id: "dpv_cloudflare",
                  name: "Cloudflare · tonypine",
                  result: "ok",
                  checked_at: domain.credential_checked_at,
                  zones: ["cycle.app", "mayor.com.br"]
                }},
               {"infrastructure.provider_account_checked",
                %{
                  account_id: account.id,
                  provider_id: "prv_magalu",
                  name: "Magalu · main",
                  result: "refused",
                  reason: "The API key was refused (401).",
                  checked_at: refused.credential_checked_at
                }},
               {"infrastructure.domain_provider_account_checked",
                %{
                  account_id: domain.id,
                  domain_provider_id: "dpv_cloudflare",
                  name: "Cloudflare · tonypine",
                  result: "refused",
                  reason: "The API token was refused (401).",
                  checked_at: domain_refused.credential_checked_at
                }}
             ]
    end

    test "a check is refused for an unknown account or a provider that is gone, and a driver no code has refuses the credential" do
      assert {:error, {:not_found, "pac_none"}} = Infrastructure.check_provider_account("pac_none")
      assert {:error, {:not_found, "dpa_none"}} = Infrastructure.check_domain_provider_account("dpa_none")

      account = magalu_account!()
      now = DateTime.utc_now()
      {:ok, _provider, []} = Store.write(fn -> with {:ok, provider} <- Store.update(Provider, "prv_magalu", %{driver: "aws"}, now), do: {:ok, provider, []} end)
      assert {:ok, %{credential_check: "refused", credential_check_reason: "No driver is named “aws”."}} = Infrastructure.check_provider_account(account.id)

      {:ok, :ok, []} = Store.write(fn -> {:ok, Store.delete(Provider, "prv_magalu"), []} end)
      assert {:error, {:unknown_provider, "prv_magalu"}} = Infrastructure.check_provider_account(account.id)
    end

    test "a check whose secret store is down writes nothing" do
      account = magalu_account!()
      before = Infrastructure.events()
      :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, Vault)
      on_exit(fn -> Supervisor.restart_child(SymphonyElixir.Supervisor, Vault) end)

      assert {:error, :secret_store_not_started} = Infrastructure.check_provider_account(account.id)
      assert read(fn -> Store.get(ProviderAccount, account.id) end) == account
      assert Infrastructure.events() == before
    end

    test "the credential never reaches a record, an event, a log line, an error reason or an environment, whether the check passes, is refused or fails" do
      magalu_marker = "magalu-marker-5c1e0b"
      cloudflare_marker = "cloudflare-marker-9d4a77"

      log =
        capture_log(fn ->
          for answer <- [:accept, :refuse, :unreachable] do
            providers_answer(answer)
            {:ok, magalu} = Infrastructure.add_provider_account("prv_magalu", %{name: "M #{answer}", credentials: %{api_key: magalu_marker}})
            cloudflare = %{name: "C #{answer}", credentials: %{api_token: cloudflare_marker}}
            {:ok, domain} = Infrastructure.add_domain_provider_account("dpv_cloudflare", cloudflare)
            {:ok, rechecked} = Infrastructure.check_provider_account(magalu.id)
            {:ok, domain_rechecked} = Infrastructure.check_domain_provider_account(domain.id)

            for record <- [magalu, domain, rechecked, domain_rechecked], marker <- [magalu_marker, cloudflare_marker] do
              refute inspect(record, limit: :infinity, printable_limit: :infinity) =~ marker
            end
          end
        end)

      reasons = read(fn -> Store.all(ProviderAccount) ++ Store.all(DomainProviderAccount) end) |> Enum.map(& &1.credential_check_reason) |> Enum.reject(&is_nil/1)
      assert "Magalu Cloud gave no answer in 15 seconds when asked to list its availability zones." in reasons and "The API key was refused (401)." in reasons

      records = inspect(read(fn -> Enum.flat_map(@entities, &Store.all/1) end), limit: :infinity, printable_limit: :infinity)
      events = inspect(Infrastructure.events(), limit: :infinity, printable_limit: :infinity)
      environment = inspect(System.get_env(), limit: :infinity, printable_limit: :infinity)
      run_environment = inspect(AgentEnv.build(), limit: :infinity, printable_limit: :infinity)
      app_env = inspect(Application.get_all_env(:symphony_elixir), limit: :infinity, printable_limit: :infinity)

      texts = [records, events, log, environment, run_environment, app_env | reasons]

      for marker <- [magalu_marker, cloudflare_marker], text <- texts do
        refute text =~ marker
      end
    end
  end

  describe "hosts" do
    test "an enrolment at Symphony's own HTTPS listener carries its authority, which the user-data writes and the download trusts" do
      start_supervised!({HostsListener, port: 0, ip: {127, 0, 0, 1}})
      port = HostsListener.port()
      ca_pem = HostsTls.ca_pem()
      assert ca_pem =~ "BEGIN CERTIFICATE"

      agent_url = "https://localhost:#{port}/agent"
      assert {:ok, minted} = Infrastructure.mint_enrolment_token("pac_owned", agent_url: agent_url)
      assert %{ca_pem: ^ca_pem, agent_url: ^agent_url, user_data: user_data} = minted

      assert user_data =~ "  - path: /etc/symphony-agent/ca.pem\n    permissions: \"0644\"\n    content: #{Jason.encode!(ca_pem)}\n"
      assert user_data =~ "--retry-delay 5 --cacert /etc/symphony-agent/ca.pem -o /usr/local/bin/symphony-agent"

      # Any other address (Tailscale's, a public name) carries none.
      assert {:ok, %{ca_pem: nil, user_data: user_data}} = Infrastructure.mint_enrolment_token("pac_owned")
      refute user_data =~ "ca.pem"
    end

    test "an enrolment token is single use, expires in an hour and trades for a host under the Owned account" do
      before = DateTime.utc_now()
      assert {:ok, minted} = Infrastructure.mint_enrolment_token("pac_owned")
      %{token: token, secret_id: secret_id, expires_at: expires_at, user_data: user_data} = minted
      assert String.starts_with?(token, secret_id <> ".")
      assert user_data == Infrastructure.enrolment_user_data(token, %{agent_url: "https://symphony.test/agent", tailnet_auth_key: nil})
      assert String.starts_with?(user_data, "#cloud-config\n")
      assert user_data =~ "content: \"#{token}\"\n"
      {:ok, expires, 0} = DateTime.from_iso8601(expires_at)
      assert DateTime.diff(expires, before) in 3_599..3_601

      assert {:ok, enrolled} = Infrastructure.enrol_host(token, %{"name" => "windows-vm", "agent_version" => "0.1.4"})
      %{host: host, agent_credential: credential} = enrolled
      assert %{name: "windows-vm", provider_account_id: "pac_owned", created_by: "person", ingress_mode: "tunnel", agent_version: "0.1.4"} = host
      assert is_binary(host.enrolled_at)
      assert String.starts_with?(credential, host.agent_credential_id <> ".")
      assert host.agent_credential_hash == :sha256 |> :crypto.hash(credential) |> Base.encode16(case: :lower)
      refute inspect(read(fn -> Store.all(Host) end)) =~ credential

      assert Infrastructure.list_hosts() == [host]
      assert {:error, :enrolment_token_used} = Infrastructure.enrol_host(token, %{name: "again"})
      assert {:error, :not_found} = Vault.fetch(secret_id)
      assert %{used_at: used_at} = read(fn -> Store.get(Secret, secret_id) end)
      assert is_binary(used_at)

      assert event_types() == ["infrastructure.enrolment_token_minted", "infrastructure.host_enrolled"]
    end

    test "a token minted for a host enrols that host" do
      now = DateTime.utc_now()
      magalu = magalu_account!()
      created = Entity.new(Host, %{name: "br-se1-a", provider_account_id: magalu.id, created_by: "symphony", region: "br-se1", ingress_mode: "public_ip"}, now)
      {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(Host, created), []} end)

      {:ok, %{token: token}} = Infrastructure.mint_enrolment_token(created.id)
      assert {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{agent_version: "0.1.4"})
      assert {host.id, host.created_by, host.region, host.agent_version} == {created.id, "symphony", "br-se1", "0.1.4"}
    end

    test "a bad token is refused, and so is an expired one, and one whose owner is gone" do
      assert {:error, {:unknown_owner, "pac_none"}} = Infrastructure.mint_enrolment_token("pac_none")
      assert {:error, :invalid_enrolment_token} = Infrastructure.enrol_host("no-dot", %{name: "x"})
      assert {:error, :invalid_enrolment_token} = Infrastructure.enrol_host("sec_none.value", %{name: "x"})

      {:ok, %{token: token, secret_id: secret_id}} = Infrastructure.mint_enrolment_token("pac_owned")
      assert {:error, :invalid_enrolment_token} = Infrastructure.enrol_host(secret_id <> ".wrong", %{name: "x"})
      assert {:error, :missing_name} = Infrastructure.enrol_host(token, %{})

      {:ok, application} = Infrastructure.put_secret("application_secret", "mayor-profile/DATABASE_URL", "postgres://x")
      assert {:error, :invalid_enrolment_token} = Infrastructure.enrol_host(application <> ".postgres://x", %{name: "x"})

      past = DateTime.utc_now() |> DateTime.add(-1) |> DateTime.to_iso8601()
      {:ok, _secret, []} = Store.write(fn -> with {:ok, secret} <- Store.update(Secret, secret_id, %{expires_at: past}, DateTime.utc_now()), do: {:ok, secret, []} end)
      assert {:error, :enrolment_token_expired} = Infrastructure.enrol_host(token, %{name: "x"})

      {:ok, lab} = Infrastructure.add_provider_account("prv_owned", %{name: "Lab"})
      {:ok, %{token: orphan}} = Infrastructure.mint_enrolment_token(lab.id)
      {:ok, _lab} = Infrastructure.remove_provider_account(lab.id)
      assert {:error, {:unknown_owner, owner}} = Infrastructure.enrol_host(orphan, %{name: "x"})
      assert owner == lab.id

      assert Infrastructure.list_hosts() == []
    end

    test "a host knows no repository: the repositories on it are a query over environments" do
      host = owned_host!()
      other = owned_host!("lab")
      refute Enum.any?(Host.fields(), &(&1 in [:repository_id, :repository, :repositories]))

      {:ok, _} = Infrastructure.save_environment("mayor-profile", "staging", %{host_id: host.id})
      {:ok, _} = Infrastructure.save_environment("cycle", "staging", %{host_id: host.id})
      {:ok, _} = Infrastructure.save_environment("cycle", "production", %{host_id: host.id})
      {:ok, _} = Infrastructure.save_environment("blog", "staging", %{host_id: other.id})

      assert Infrastructure.repositories_on_host(host.id) == ["cycle", "mayor-profile"]
      assert Infrastructure.repositories_on_host(other.id) == ["blog"]
      assert Infrastructure.repositories_on_host("hst_none") == []
    end

    test "a host whose agent declined a start permanently refuses runs until its agent restarts or the build changes" do
      host = owned_host!()
      report = %{status: "live", services: %{}, machine: %{}, agent_started_at: "2026-12-08T09:00:00Z"}
      {:ok, reported} = Infrastructure.report_host(host.id, report)
      assert reported.last_report["agent_started_at"] == "2026-12-08T09:00:00Z"
      assert Infrastructure.run_start_refusal(reported) == nil

      # An agent started after the last report declines before its own first report: the refusal is
      # keyed on its start, so the report it then sends leaves it standing.
      events = event_types()
      assert :ok = Infrastructure.refuse_run_starts(host.id, "run-1", "2026-12-08T09:30:00Z", String.duplicate("x", 1_200))
      assert event_types() == events
      [refusing] = Infrastructure.list_hosts()
      assert Infrastructure.run_start_refusal(refusing) == String.duplicate("x", 1_000)
      assert Infrastructure.get_host_run_start_refusal(host.id) == {refusing.name, String.duplicate("x", 1_000)}
      assert Infrastructure.get_host_run_start_refusal("hst_none") == nil

      # The declining agent reports: it still refuses.
      {:ok, again} = Infrastructure.report_host(host.id, %{report | agent_started_at: "2026-12-08T09:30:00Z"})
      assert Infrastructure.run_start_refusal(again) == String.duplicate("x", 1_000)

      # Symphony runs another build: what the agent declined may be mended.
      previous_build = Application.get_env(:symphony_elixir, :build)
      Application.put_env(:symphony_elixir, :build, runner_tree: String.duplicate("b", 40))
      on_exit(fn -> restore_build(previous_build) end)
      assert Infrastructure.run_start_refusal(again) == nil
      restore_build(previous_build)

      # Its agent restarted.
      {:ok, restarted} = Infrastructure.report_host(host.id, %{report | agent_started_at: "2026-12-08T10:00:00Z"})
      assert Infrastructure.run_start_refusal(restarted) == nil
      assert Infrastructure.get_host_run_start_refusal(host.id) == nil

      # An agent that names no start: the refusal stands until one reports a start of its own.
      :ok = Infrastructure.refuse_run_starts(host.id, "run-3", nil, "this host has no runner cache")
      refusal = hd(Infrastructure.list_hosts()).start_refusal
      assert Infrastructure.run_start_refusal(%{restarted | start_refusal: refusal}) == nil
      {:ok, unnamed} = Infrastructure.report_host(host.id, Map.delete(report, :agent_started_at))
      assert Infrastructure.run_start_refusal(unnamed) == "this host has no runner cache"

      assert Infrastructure.refuse_run_starts("hst_none", "run-1", nil, "gone") == {:error, {:unknown_host, "hst_none"}}
    end

    test "the steps that need a driver or the agent wait for them" do
      assert Infrastructure.create_host("pac_owned", %{}) == {:error, :not_yet}
    end
  end

  describe "environments" do
    test "saving an environment appends a numbered revision and makes it current" do
      host = owned_host!()
      domain = cloudflare_account!()
      services = %{site: %{size: "s"}, api: %{size: "s", public_cache: true}, postgres: %{disk_gb: 20}}
      domain_attrs = %{name: "mayor.com.br", domain_provider_account_id: domain.id, proxied: true}

      assert {:ok, first} =
               Infrastructure.save_environment("mayor-profile", "production", %{
                 host_id: host.id,
                 services: services,
                 domain: domain_attrs,
                 rollout: %{health_path: "/healthz", drain_seconds: 15},
                 saved_by: "tony"
               })

      assert %{number: 1, saved_by: "tony"} = first
      assert first.services == %{"site" => %{"size" => "s"}, "api" => %{"size" => "s", "public_cache" => true}, "postgres" => %{"disk_gb" => 20}}
      assert first.domain["domain_provider_account_id"] == domain.id
      assert first.rollout == %{"health_path" => "/healthz", "drain_seconds" => 15}

      assert [environment] = Infrastructure.list_environments("mayor-profile")

      # An apply's steps and a failure's cause wait for the apply ticket: a saved environment has neither.
      assert %{repository_id: "mayor-profile", name: "production", applied_revision_id: nil, status: "draft", steps: nil, cause: nil} = environment
      assert {environment.host_id, environment.current_revision_id} == {host.id, first.id}

      assert {:ok, second} = Infrastructure.save_environment("mayor-profile", "production", %{host_id: host.id, services: %{site: %{size: "m"}}, status: "live"})
      assert {second.number, second.environment_id} == {2, environment.id}
      assert [changed] = Infrastructure.list_environments("mayor-profile")
      assert {changed.current_revision_id, changed.status, changed.created_at} == {second.id, "live", environment.created_at}

      {:ok, third} = Infrastructure.save_environment("mayor-profile", "production", %{host_id: host.id})
      assert {third.number, third.services} == {3, %{}}
      assert [%{status: "live"}] = Infrastructure.list_environments("mayor-profile")

      assert read(fn -> Store.get(EnvironmentRevision, first.id) end) == first
      assert Infrastructure.list_environments("cycle") == []

      [saved | _] = Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.environment_saved"))
      assert saved.payload == %{environment_id: environment.id, repository_id: "mayor-profile", name: "production", revision_id: first.id, number: 1, host_id: host.id}
    end

    test "a save is refused for an unknown host, a service outside the catalogue or an unknown domain account" do
      host = owned_host!()
      assert {:error, {:unknown_host, "hst_none"}} = Infrastructure.save_environment("r", "staging", %{host_id: "hst_none"})
      assert {:error, {:unknown_host, nil}} = Infrastructure.save_environment("r", "staging", %{})
      {:ok, %{host: machine}} = Infrastructure.enrol_machine("pac_owned", %{name: "windows-pc"})
      assert {:error, {:host_is_a_machine, _id} = refused} = Infrastructure.save_environment("r", "staging", %{host_id: machine.id})
      assert Infrastructure.refusal_message(refused) =~ "put the environment on its host VM"
      assert {:error, {:unknown_services, ["mongo"]}} = Infrastructure.save_environment("r", "staging", %{host_id: host.id, services: %{"mongo" => %{}, site: %{}}})
      assert {:error, :invalid_services} = Infrastructure.save_environment("r", "staging", %{host_id: host.id, services: ["site"]})

      assert {:error, {:unknown_domain_provider_account, "dpa_none"}} =
               Infrastructure.save_environment("r", "staging", %{host_id: host.id, domain: %{"domain_provider_account_id" => "dpa_none"}})

      assert {:error, :invalid_domain} = Infrastructure.save_environment("r", "staging", %{host_id: host.id, domain: "mayor.com.br"})
      assert Infrastructure.list_environments("r") == []

      # "@" is Symphony's own secrets' scope: no environment's repository is named in it.
      assert {:error, {:reserved_repository_id, "@symphony"}} = Infrastructure.save_environment("@symphony", "staging", %{host_id: host.id})
      assert Infrastructure.list_environments("@symphony") == []

      # A moving site's maintenance page is the project `<repository>-<environment>-maintenance`: no environment's own
      # project may be named so, whichever repository it is of.
      for name <- ["maintenance", "production-maintenance", "Production Maintenance"] do
        assert {:error, {:reserved_environment_name, ^name}} = Infrastructure.save_environment("shop-production", name, %{host_id: host.id})
      end

      assert Infrastructure.refusal_message({:reserved_environment_name, "maintenance"}) ==
               "An environment's name can't be maintenance or end in -maintenance: Symphony names a moving site's maintenance page so."

      assert {:ok, _revision} = Infrastructure.save_environment("shop", "premaintenance", %{host_id: host.id})
    end
  end

  describe "secrets" do
    test "put_secret keeps the value in the store under one id per owner or name, and the index holds no value" do
      assert {:ok, id} = Infrastructure.put_secret("application_secret", "mayor-profile/DATABASE_URL", "postgres://u:p4ss@db/mayor")
      assert {:ok, ^id} = Infrastructure.put_secret(:application_secret, "mayor-profile/DATABASE_URL", "postgres://u:n3w@db/mayor")
      assert {:ok, "postgres://u:n3w@db/mayor"} = Vault.fetch(id)

      assert {:ok, state_id} = Infrastructure.put_secret("opentofu_state", "hst_1", %{"resources" => ["tunnel"], "token" => "tun-9"})
      assert {:ok, credential_id} = Infrastructure.put_secret("provider_credential", "pac_x", %{"api_key" => "k"})

      assert [
               %{kind: "application_secret", name: "mayor-profile/DATABASE_URL", owner_id: nil},
               %{kind: "opentofu_state", owner_id: "hst_1"},
               %{kind: "provider_credential", owner_id: "pac_x"}
             ] = read(fn -> Store.all(Secret) end)

      assert Enum.map(read(fn -> Store.all(Secret) end), & &1.id) == [id, state_id, credential_id]
      assert Enum.count(event_types(), &(&1 == "infrastructure.secret_put")) == 4
    end

    test "put_secret refuses an unknown kind, an enrolment token, a bad application name and a blank owner" do
      assert {:error, {:unknown_secret_kind, "password"}} = Infrastructure.put_secret("password", "x", "v")
      assert {:error, {:minted_only, "enrolment_token"}} = Infrastructure.put_secret("enrolment_token", "pac_owned", "v")
      assert {:error, {:invalid_secret_name, "DATABASE_URL"}} = Infrastructure.put_secret("application_secret", "DATABASE_URL", "v")
      assert {:error, {:invalid_secret_name, "/X"}} = Infrastructure.put_secret("application_secret", "/X", "v")
      # "@" scopes no repository: only Symphony's own, `@symphony`, names anything.
      assert {:error, {:invalid_secret_name, "@web/X"}} = Infrastructure.put_secret("application_secret", "@web/X", "v")
      assert {:error, {:invalid_secret_name, "@symphony/"}} = Infrastructure.put_secret("application_secret", "@symphony/", "v")
      assert {:ok, _id} = Infrastructure.put_secret("application_secret", "@symphony/X", "v")
      assert {:error, :missing_owner} = Infrastructure.put_secret("opentofu_state", " ", "v")
    end

    test "the image pull credential is put trimmed, refused blank or flag-like, and read back only as set" do
      assert Infrastructure.image_pull_credential_state() == :not_set
      assert {:error, {:invalid_field, "username"}} = Infrastructure.put_image_pull_credential(" ", "fake-pull-token")
      assert {:error, {:invalid_field, "username"}} = Infrastructure.put_image_pull_credential("-u", "fake-pull-token")
      assert {:error, {:missing_field, "token"}} = Infrastructure.put_image_pull_credential("puller", "  ")
      assert Infrastructure.image_pull_credential_state() == :not_set

      assert :ok = Infrastructure.put_image_pull_credential(" puller ", " fake-pull-token ")
      assert Infrastructure.image_pull_credential_state() == :set
      assert [%{name: "@symphony/image-pull:ghcr.io", id: id}] = read(fn -> Store.all(Secret) end)
      assert {:ok, %{"username" => "puller", "token" => "fake-pull-token"}} = Vault.fetch(id)
    end

    test "a credential ghcr refused is handed out no more, until a person puts another" do
      host = owned_host!()
      other = owned_host!("lab")
      image = SymphonyElixir.BuildInfo.run_image_repository() <> ":tree"
      :ok = RunStore.put_run_spec("run-1", %{run_id: "run-1", host_id: host.id, ticket: %{repo_key: "web", issue_id: "issue-1"}, image: image})
      :ok = Infrastructure.put_image_pull_credential("puller", "fake-pull-token")
      assert {:ok, %{"set_at" => set_at}} = Infrastructure.image_pull_credential(host.id, "run-1")

      # Another host, a run it does not hold, or a credential put since: nothing is refused.
      assert Infrastructure.refuse_image_pull_credential(other.id, "run-1", set_at) == {:error, :not_found}
      assert Infrastructure.refuse_image_pull_credential(host.id, "run-1", "2026-01-01T00:00:00Z") == :ok
      assert Infrastructure.image_pull_credential_state() == :set

      assert Infrastructure.refuse_image_pull_credential(host.id, "run-1", set_at) == :ok
      assert Infrastructure.image_pull_credential_state() == :refused
      assert Infrastructure.image_pull_credential(host.id, "run-1") == {:error, :pull_credential_refused}
      assert Enum.count(event_types(), &(&1 == "infrastructure.secret_refused")) == 1

      # Said again, it is one refusal.
      assert Infrastructure.refuse_image_pull_credential(host.id, "run-1", set_at) == :ok
      assert Enum.count(event_types(), &(&1 == "infrastructure.secret_refused")) == 1

      :ok = Infrastructure.put_image_pull_credential("puller", "fake-new-token")
      assert Infrastructure.image_pull_credential_state() == :set
      assert {:ok, %{"token" => "fake-new-token"}} = Infrastructure.image_pull_credential(host.id, "run-1")
    end

    test "the Claude token is Symphony's own secret, expiring a year after it is put, never read back" do
      assert Infrastructure.claude_connection() == %{connected: false, expired: false, set_at: nil, expires_at: nil}
      assert Infrastructure.claude_credential_name() == "CLAUDE_CODE_OAUTH_TOKEN"

      assert {:ok, connection} = Infrastructure.put_claude_token("sk-ant-oat01-fake")
      assert %{connected: true, expired: false, set_at: set_at, expires_at: expires_at} = connection
      refute inspect(connection) =~ "sk-ant-oat01-fake"
      {:ok, set, _} = DateTime.from_iso8601(set_at)
      {:ok, expires, _} = DateTime.from_iso8601(expires_at)
      assert DateTime.diff(expires, set, :day) == 365
      assert [%{name: "@symphony/CLAUDE_CODE_OAUTH_TOKEN", id: id}] = read(fn -> Store.all(Secret) end)
      assert {:ok, "sk-ant-oat01-fake"} = Vault.fetch(id)

      # Reconnected: the same secret, the new token.
      assert {:ok, %{connected: true}} = Infrastructure.put_claude_token("sk-ant-oat01-fake-2")
      assert [%{id: ^id}] = read(fn -> Store.all(Secret) end)
      assert {:ok, "sk-ant-oat01-fake-2"} = Vault.fetch(id)
      assert Enum.count(event_types(), &(&1 == "infrastructure.secret_put")) == 2
      refute inspect(Infrastructure.events()) =~ "sk-ant-oat01"

      # Past its expiry it reads as expired, still connected.
      assert %{connected: true, expired: true} = Infrastructure.claude_connection(DateTime.add(expires, 1, :day))
    end

    test "a Claude token stored without an expiry never reads as expired" do
      {:ok, _id} = Infrastructure.put_secret("application_secret", "@symphony/CLAUDE_CODE_OAUTH_TOKEN", "sk-ant-oat01-fake")
      assert %{connected: true, expired: false, expires_at: nil} = Infrastructure.claude_connection()
    end

    test "disconnecting Claude deletes the token and its index row, once" do
      assert Infrastructure.disconnect_claude() == :ok
      refute "infrastructure.secret_removed" in event_types()

      {:ok, %{connected: true}} = Infrastructure.put_claude_token("sk-ant-oat01-fake")
      [%{id: id}] = read(fn -> Store.all(Secret) end)

      assert Infrastructure.disconnect_claude() == :ok
      assert read(fn -> Store.all(Secret) end) == []
      assert Vault.fetch(id) != {:ok, "sk-ant-oat01-fake"}
      assert Infrastructure.claude_connection().connected == false
      assert [%{type: "infrastructure.secret_removed", payload: payload}] = Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.secret_removed"))
      assert payload.name == "@symphony/CLAUDE_CODE_OAUTH_TOKEN"

      assert Infrastructure.disconnect_claude() == :ok
      assert Enum.count(event_types(), &(&1 == "infrastructure.secret_removed")) == 1
    end

    test "a login's refusal reads as Claude Code's own words" do
      assert Infrastructure.refusal_message(:no_code) == ClaudeLogin.reason_message(:no_code)
    end

    test "every refusal a Claude login can meet reads as a plain sentence, never a reason term" do
      login_reasons = [
        :claude_code_not_found,
        :no_pseudo_terminal,
        :no_authorization_url,
        :no_code,
        :finish_timeout,
        :replaced,
        :code_already_sent,
        {:missing_field, "code"},
        {:unknown_login, "cll_1"},
        {:claude_code_exited, 1},
        {:claude_login_failed, "That code wasn't accepted."}
      ]

      for reason <- login_reasons do
        assert Infrastructure.refusal_message(reason) == ClaudeLogin.reason_message(reason)
      end

      store_sentences = [
        {{:secret_store_unreadable, :decrypt_failed}, "Symphony can't read its saved secrets: the key it keeps them with has changed."},
        {{:secret_store_unreadable, :not_a_store}, "Symphony can't read its saved secrets."},
        {{:secret_store_unreadable, :eacces}, "Symphony can't read its saved secrets."},
        {:key_missing, "Symphony's saved secrets were locked with a key it can no longer find."},
        {{:secret_store_unavailable, {:keychain_read_failed, 1}}, "Symphony can't open its saved secrets: the key they are kept with could not be read."},
        {:secret_store_not_started, "Symphony's secret store isn't running."},
        {{:key_source_crashed, RuntimeError}, "Symphony couldn't read the key its saved secrets are kept with."}
      ]

      for {reason, sentence} <- store_sentences do
        assert Infrastructure.refusal_message(reason) == sentence
      end

      for {reason, _sentence} <- store_sentences, reason <- login_reasons ++ [reason] do
        message = Infrastructure.refusal_message(reason)
        refute message =~ ~r/[{}:]\w|_/, "#{inspect(reason)} reads #{message}"
      end
    end

    test "a refusal of a field or a credential field names it in words" do
      assert Infrastructure.refusal_message({:missing_field, "provider_id"}) == "Enter the provider id."
      assert Infrastructure.refusal_message({:invalid_field, "default_region"}) == "The default region isn't valid."
      assert Infrastructure.refusal_message({:missing_credential_fields, ["api_key", :secret_key]}) == "Enter the api key, secret key."
      assert Infrastructure.refusal_message({:unknown_credential_fields, ["token"]}) == "This provider takes no token."
      assert Infrastructure.refusal_message({:unknown_services, ["cache"]}) == "An environment's services are site, api, worker, postgres, redis."
      assert Infrastructure.refusal_message({:unknown_host, "hst_1"}) == "Symphony knows no such host."
      assert Infrastructure.refusal_message(:not_found) == "Symphony has no such record."
    end

    test "a pull credential stored before a refusal was recorded reads as set" do
      {:ok, _id} = Infrastructure.put_secret("application_secret", "@symphony/image-pull:ghcr.io", %{"username" => "u", "token" => "fake"})
      [secret] = read(fn -> Store.all(Secret) end)
      :ok = :mnesia.dirty_write({Secret.table(), secret.id, Map.delete(secret, :refused_at)})
      assert Infrastructure.image_pull_credential_state() == :set
    end

    test "a run that names an environment's secret is not given it" do
      host = owned_host!()
      names = ["production/POSTGRES_PASSWORD", "API_KEY"]
      :ok = RunStore.put_run_spec("run-1", %{run_id: "run-1", host_id: host.id, ticket: %{repo_key: "web", issue_id: "issue-1"}, credentials: names})
      for name <- names, do: {:ok, _id} = Infrastructure.put_secret("application_secret", "web/" <> name, "value")

      assert Infrastructure.run_secret(host.id, "run-1", "API_KEY") == {:ok, "value"}
      assert Infrastructure.run_secret(host.id, "run-1", "production/POSTGRES_PASSWORD") == {:error, :not_found}
    end

    test "a stored pull credential of another shape is no credential" do
      host = owned_host!()
      image = SymphonyElixir.BuildInfo.run_image_repository() <> ":tree"
      :ok = RunStore.put_run_spec("run-1", %{run_id: "run-1", host_id: host.id, ticket: %{repo_key: "web", issue_id: "issue-1"}, image: image})
      {:ok, _id} = Infrastructure.put_secret("application_secret", "@symphony/image-pull:ghcr.io", "plain")

      assert Infrastructure.image_pull_credential(host.id, "run-1") == {:error, :no_pull_credential}
      # What a host could not be handed is no credential to the dispatch gate either.
      assert Infrastructure.image_pull_credential_state() == :not_set
    end

    test "a pull credential whose value the secret store no longer holds is not set" do
      :ok = Infrastructure.put_image_pull_credential("puller", "fake-pull-token")
      [secret] = read(fn -> Store.all(Secret) end)
      :ok = SymphonyElixir.Infrastructure.Secrets.Store.delete(secret.id)

      assert Infrastructure.image_pull_credential_state() == :not_set
    end

    test "host_capacity is nil for a host that never reported" do
      assert Infrastructure.host_capacity("hst_none") == nil
    end

    test "secret_names_for_host names the application secrets of the repositories on that host" do
      host = owned_host!()
      other = owned_host!("lab")
      {:ok, _} = Infrastructure.save_environment("mayor-profile", "staging", %{host_id: host.id})
      {:ok, _} = Infrastructure.save_environment("blog", "staging", %{host_id: other.id})

      for name <- ["mayor-profile/REDIS_URL", "mayor-profile/DATABASE_URL", "blog/DATABASE_URL", "mayor-profile-old/KEY"] do
        {:ok, _} = Infrastructure.put_secret("application_secret", name, "value of " <> name)
      end

      assert Infrastructure.secret_names_for_host(host.id) == ["mayor-profile/DATABASE_URL", "mayor-profile/REDIS_URL"]
      assert Infrastructure.secret_names_for_host("hst_none") == []
    end

    test "an environment stored under Symphony's own scope opens none of Symphony's secrets to its host" do
      host = owned_host!()
      {:ok, _} = Infrastructure.put_secret("application_secret", "@symphony/AGENT_TOKEN", "symphony's own")
      # Written past save_environment/3, which refuses the key: the host's reads must refuse it too.
      environment = Entity.new(Environment, %{id: "env_symphony", repository_id: "@symphony", name: "staging", host_id: host.id}, DateTime.utc_now())
      {:atomic, :ok} = :mnesia.transaction(fn -> :mnesia.write({Environment.table(), environment.id, environment}) end)

      assert Infrastructure.secret_names_for_host(host.id) == []
      assert Infrastructure.agent_secret(host.id, "@symphony/AGENT_TOKEN") == {:error, :not_found}
      assert Infrastructure.repositories_on_host(host.id) == []
    end

    test "a write whose secret store is down writes nothing" do
      :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, Vault)
      on_exit(fn -> Supervisor.restart_child(SymphonyElixir.Supervisor, Vault) end)

      assert {:error, :secret_store_not_started} = Infrastructure.put_secret("application_secret", "r/KEY", "v")
      magalu = %{name: "M", credentials: %{api_key: "k"}}
      assert {:error, :secret_store_not_started} = Infrastructure.add_provider_account("prv_magalu", magalu)
      assert {:error, :secret_store_not_started} = Infrastructure.mint_enrolment_token("pac_owned")
      assert read(fn -> Store.all(Secret) end) == []
      assert Infrastructure.events() == []
    end

    test "a row write that fails takes its value back out of the secret store, and the account, token or secret is not kept" do
      {:ok, kept_id} = Infrastructure.put_secret("application_secret", "mayor-profile/KEY", "old value")
      before = Infrastructure.events()
      values_before = decrypted_store()

      read_only!(ProviderAccount)
      magalu = %{name: "M", credentials: %{api_key: @magalu_key}}
      assert {:error, _reason} = Infrastructure.add_provider_account("prv_magalu", magalu)

      read_only!(DomainProviderAccount)
      cloudflare = %{name: "C", credentials: %{api_token: @cloudflare_token}}
      assert {:error, _reason} = Infrastructure.add_domain_provider_account("dpv_cloudflare", cloudflare)

      read_only!(Secret)
      assert {:error, _reason} = Infrastructure.mint_enrolment_token("pac_owned")
      assert {:error, _reason} = Infrastructure.put_secret("application_secret", "mayor-profile/NEW", "new value")
      assert {:error, _reason} = Infrastructure.put_secret("application_secret", "mayor-profile/KEY", "changed value")

      read_write!([ProviderAccount, DomainProviderAccount, Secret])
      assert [%{id: ^kept_id}] = read(fn -> Store.all(Secret) end)
      assert read(fn -> Store.all(ProviderAccount) end) |> Enum.map(& &1.id) == ["pac_owned"]
      assert read(fn -> Store.all(DomainProviderAccount) end) == []
      assert Infrastructure.events() == before

      # The secret store holds only the value the kept row names, as it was before the failed change.
      assert {:ok, "old value"} = Vault.fetch(kept_id)
      assert decrypted_store() == values_before
      assert %{^kept_id => "old value"} = values_before
    end

    test "no secret value and no store key appears in a record, an event, a log line, the engine's environment or a run's" do
      log =
        capture_log(fn ->
          magalu_account!()
          cloudflare_account!()
          host = owned_host!()
          {:ok, _} = Infrastructure.save_environment("mayor-profile", "staging", %{host_id: host.id})
          {:ok, _} = Infrastructure.put_secret("application_secret", "mayor-profile/DATABASE_URL", "postgres://u:p4ss-91d@db")
          {:ok, _} = Infrastructure.put_secret("opentofu_state", host.id, %{"tunnel_token" => "tun-55e1"})
        end)

      {:ok, key} = MemoryKey.fetch_key([])
      keys = [Base.encode16(key), Base.encode16(key, case: :lower), Base.encode64(key)]
      values = [@magalu_key, @cloudflare_token, "p4ss-91d", "tun-55e1" | keys]

      records = inspect(read(fn -> Enum.flat_map(@entities, &Store.all/1) end), limit: :infinity, printable_limit: :infinity)
      events = inspect(Infrastructure.events(), limit: :infinity, printable_limit: :infinity)
      environment = inspect(System.get_env(), limit: :infinity, printable_limit: :infinity)
      run_environment = inspect(AgentEnv.build(), limit: :infinity, printable_limit: :infinity)
      status = inspect(:sys.get_status(Vault), limit: :infinity, printable_limit: :infinity)
      file = File.read!(Vault.default_file())

      for value <- values, text <- [records, events, log, environment, run_environment, status, file] do
        refute text =~ value
      end

      assert Infrastructure.events() |> Enum.map(& &1.issue_id) |> Enum.uniq() == ["infrastructure"]
    end

    test "the infrastructure stream is in the ticket events table, on no ticket and out of the Journal" do
      _account = magalu_account!()

      assert [%{repo_key: nil, issue_id: "infrastructure"} | _] = Infrastructure.events()
      assert RunStore.list_all_ticket_events() |> Enum.filter(&(&1.issue_id == "infrastructure")) == []
      assert RunStore.list_ticket_events("infrastructure", []) == []
      assert :mnesia.dirty_read(:symphony_run_store_ticket_events, {:subject, :infrastructure}) |> length() == 3
      refute File.exists?(Path.join(SymphonyElixir.Paths.logs_root(), "infrastructure.log"))
    end
  end

  defp restart_run_store do
    case Supervisor.terminate_child(SymphonyElixir.Supervisor, RunStore) do
      :ok -> :ok
      {:error, :not_found} -> if pid = Process.whereis(RunStore), do: GenServer.stop(pid), else: :ok
    end

    case Supervisor.restart_child(SymphonyElixir.Supervisor, RunStore) do
      {:ok, _pid} -> :ok
      {:error, :not_found} -> with({:ok, _pid} <- GenServer.start(RunStore, [], name: RunStore), do: :ok)
    end
  end

  defp restore_build(nil), do: Application.delete_env(:symphony_elixir, :build)
  defp restore_build(build), do: Application.put_env(:symphony_elixir, :build, build)
end
