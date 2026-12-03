defmodule SymphonyElixir.InfrastructureTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{AgentEnv, Infrastructure}

  alias SymphonyElixir.Infrastructure.{
    DomainProvider,
    DomainProviderAccount,
    Entity,
    Environment,
    EnvironmentRevision,
    Host,
    HostManifest,
    HostReport,
    Provider,
    ProviderAccount,
    Secret,
    Seed,
    Store
  }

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

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    :ok
  end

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
               {"prv_owned", "Owned", "none", "host"}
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

      assert [%{id: "dpv_cloudflare", name: "Cloudflare", driver: "cloudflare", credential_fields: [%{"name" => "api_token", "secret" => true}]}] =
               Infrastructure.list_domain_providers()

      assert %{provider_id: "prv_owned", name: "Owned", credential_secret_id: nil} = read(fn -> Store.get(ProviderAccount, "pac_owned") end)
    end

    test "the seed is data from its file, written once: a repeat changes nothing" do
      assert Seed.rows()["providers"] |> Enum.map(& &1["id"]) == ["prv_magalu", "prv_locaweb", "prv_owned"]
      before = Infrastructure.list_providers()

      {:ok, :ok, []} = Store.write(fn -> {:ok, Seed.write(DateTime.add(DateTime.utc_now(), 60)), []} end)

      assert Infrastructure.list_providers() == before
    end

    test "the store seeds them when it starts" do
      for entity <- [Provider, DomainProvider, ProviderAccount], do: {:atomic, :ok} = :mnesia.clear_table(entity.table())
      assert Infrastructure.list_providers() == []

      restart_run_store()

      assert Infrastructure.list_providers() |> Enum.map(& &1.id) |> Enum.sort() == ["prv_locaweb", "prv_magalu", "prv_owned"]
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

      assert %{provider_id: "prv_magalu", name: "Magalu · main", default_region: "br-se1", credential_check: nil} = account
      assert {:ok, %{"api_key" => @magalu_key}} = Vault.fetch(account.credential_secret_id)
      assert read(fn -> Store.get(ProviderAccount, account.id) end) == account

      assert %{kind: "provider_credential", owner_id: owner} = read(fn -> Store.get(Secret, account.credential_secret_id) end)
      assert owner == account.id

      domain = cloudflare_account!()
      assert %{domain_provider_id: "dpv_cloudflare", zones: ["mayor.com.br"]} = domain
      assert {:ok, %{"api_token" => @cloudflare_token}} = Vault.fetch(domain.credential_secret_id)

      assert event_types() == [
               "infrastructure.secret_put",
               "infrastructure.provider_account_added",
               "infrastructure.secret_put",
               "infrastructure.domain_provider_account_added"
             ]
    end

    test "an account at a provider with no credential fields holds no secret" do
      assert {:ok, %{credential_secret_id: nil, provider_id: "prv_owned"}} = Infrastructure.add_provider_account("prv_owned", %{name: "Lab"})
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
      assert {:error, {:account_in_use, [host_id]}} = Infrastructure.remove_provider_account("pac_owned")
      assert host_id == host.id

      domain = cloudflare_account!()
      {:ok, _revision} = Infrastructure.save_environment("mayor-profile", "production", %{host_id: host.id, domain: %{name: "mayor.com.br", domain_provider_account_id: domain.id}})
      [environment] = Infrastructure.list_environments("mayor-profile")
      assert {:error, {:account_in_use, [environment_id]}} = Infrastructure.remove_domain_provider_account(domain.id)
      assert environment_id == environment.id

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

    test "checking a credential waits for the drivers" do
      assert Infrastructure.check_provider_account("pac_owned") == {:error, :not_yet}
      assert Infrastructure.check_domain_provider_account("dpa_1") == {:error, :not_yet}
    end
  end

  describe "hosts" do
    test "an enrolment token is single use, expires in an hour and trades for a host under the Owned account" do
      before = DateTime.utc_now()
      assert {:ok, minted} = Infrastructure.mint_enrolment_token("pac_owned")
      %{token: token, secret_id: secret_id, expires_at: expires_at} = minted
      assert String.starts_with?(token, secret_id <> ".")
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

    test "the steps that need a driver or the agent wait for them" do
      assert Infrastructure.create_host("pac_owned", %{}) == {:error, :not_yet}
      assert Infrastructure.report_host("hst_1", %{}) == {:error, :not_yet}
      assert Infrastructure.manifest_for_host("hst_1") == {:error, :not_yet}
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

      assert %{repository_id: "mayor-profile", name: "production", applied_revision_id: nil, status: "draft"} = environment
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
      assert {:error, {:unknown_services, ["mongo"]}} = Infrastructure.save_environment("r", "staging", %{host_id: host.id, services: %{"mongo" => %{}, site: %{}}})
      assert {:error, :invalid_services} = Infrastructure.save_environment("r", "staging", %{host_id: host.id, services: ["site"]})

      assert {:error, {:unknown_domain_provider_account, "dpa_none"}} =
               Infrastructure.save_environment("r", "staging", %{host_id: host.id, domain: %{"domain_provider_account_id" => "dpa_none"}})

      assert {:error, :invalid_domain} = Infrastructure.save_environment("r", "staging", %{host_id: host.id, domain: "mayor.com.br"})
      assert Infrastructure.list_environments("r") == []
    end

    test "plan, apply and deploy wait for the drivers and the agent" do
      assert Infrastructure.plan_environment("env_1") == {:error, :not_yet}
      assert Infrastructure.apply_environment("env_1") == {:error, :not_yet}
      assert Infrastructure.publish_deploy("mayor-profile", "8c1f") == {:error, :not_yet}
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
      assert {:error, :missing_owner} = Infrastructure.put_secret("opentofu_state", " ", "v")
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
      assert :mnesia.dirty_read(:symphony_run_store_ticket_events, {:subject, :infrastructure}) |> length() == 2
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
end
