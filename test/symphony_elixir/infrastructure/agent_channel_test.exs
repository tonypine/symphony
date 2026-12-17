defmodule SymphonyElixir.Infrastructure.AgentChannelTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure}
  alias SymphonyElixir.SavedEnvironments
  alias SymphonyElixir.Infrastructure.Drivers.Driver
  alias SymphonyElixir.Infrastructure.{Environment, Host, HostManifest, HostReport, Secret, Store}
  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault

  @tailnet_credentials %{name: "Tailnet", credentials: %{oauth_client_id: "id", oauth_client_secret: "secret"}}

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    tailscale_answers(:accept)
    :ok
  end

  # Tailscale's API, as the driver reads it: `:accept`, or `:refuse_keys` (a client that may not mint keys).
  defp tailscale_answers(answer) do
    test = self()

    Req.Test.stub(Driver, fn conn ->
      send(test, {:tailscale, conn.request_path})

      {status, body} =
        case {answer, conn.request_path} do
          {_answer, "/api/v2/oauth/token"} -> {200, %{"access_token" => "ts-access"}}
          {:accept, "/api/v2/tailnet/-/keys"} -> {200, %{"key" => "tskey-auth-marker"}}
          {:refuse_keys, "/api/v2/tailnet/-/keys"} -> {403, %{"message" => "missing scope"}}
        end

      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)
  end

  defp enrolled!(name \\ "windows-vm") do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, enrolled} = Infrastructure.enrol_host(token, %{name: name, agent_version: "0.1.0"})
    enrolled
  end

  defp event_types, do: Enum.map(Infrastructure.events(), & &1.type)
  defp read(fun), do: Store.read(fun)

  describe "enrolment" do
    test "with no network account, cloud-init carries the channel's address and no tailnet key" do
      {:ok, %{token: token, user_data: user_data}} = Infrastructure.mint_enrolment_token("pac_owned")

      assert user_data =~ ~s(content: "#{token}")
      assert user_data =~ ~s(- path: /etc/symphony-agent/url\n    permissions: "0644"\n    content: "https://symphony.test/agent")
      assert user_data =~ "packages: [docker.io, docker-compose-v2, curl]"
      assert user_data =~ "systemctl enable --now symphony-agent"
      assert user_data =~ "/binary/$(dpkg --print-architecture)"
      refute user_data =~ "tailscale"
      refute_received {:tailscale, _path}
    end

    test "the caller's address wins, trimmed; an address that is not http(s) is refused" do
      {:ok, %{user_data: user_data}} = Infrastructure.mint_enrolment_token("pac_owned", agent_url: "http://192.168.1.20:4000/agent/")
      assert user_data =~ ~s(content: "http://192.168.1.20:4000/agent")

      assert Infrastructure.mint_enrolment_token("pac_owned", agent_url: "ftp://x/agent") == {:error, {:invalid_agent_url, "ftp://x/agent"}}
      assert Infrastructure.mint_enrolment_token("pac_owned", agent_url: "nohost") == {:error, {:invalid_agent_url, "nohost"}}
      assert Infrastructure.mint_enrolment_token("pac_owned", agent_url: 42) == {:error, {:invalid_agent_url, 42}}
    end

    test "with no address configured and no Tailscale answering, the mint is refused" do
      previous = Application.get_env(:symphony_elixir, :host_agent)
      on_exit(fn -> Application.put_env(:symphony_elixir, :host_agent, previous) end)
      Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: "/nonexistent/tailscale")

      assert Infrastructure.mint_enrolment_token("pac_owned") == {:error, :no_agent_url}
      assert Infrastructure.events() == []
    end

    test "with a Tailscale account, the machine joins the tailnet with a single-use key and then forgets it" do
      {:ok, _account} = Infrastructure.add_provider_account("prv_tailscale", @tailnet_credentials)
      assert_received {:tailscale, "/api/v2/oauth/token"}

      {:ok, %{user_data: user_data}} = Infrastructure.mint_enrolment_token("pac_owned")

      assert_received {:tailscale, "/api/v2/tailnet/-/keys"}
      assert user_data =~ ~s(- path: /etc/symphony-agent/tailnet-auth-key\n    permissions: "0600"\n    content: "tskey-auth-marker")
      assert user_data =~ "curl -fsSL https://tailscale.com/install.sh | sh"
      assert user_data =~ "rm -f /etc/symphony-agent/tailnet-auth-key"

      [join, download] = for line <- String.split(user_data, "\n"), line =~ ~r/tailscale up|curl -fsSL --retry/, do: line
      assert join =~ "tailscale up" and download =~ "--retry"
      refute Enum.any?(Infrastructure.events(), &(inspect(&1.payload) =~ "tskey"))
    end

    test "a Tailscale account that may not mint keys refuses the mint, and no token is minted" do
      {:ok, _account} = Infrastructure.add_provider_account("prv_tailscale", @tailnet_credentials)
      tailscale_answers(:refuse_keys)

      assert Infrastructure.mint_enrolment_token("pac_owned") == {:error, {:credential_refused, "The OAuth client was refused (403)."}}
      refute "infrastructure.enrolment_token_minted" in event_types()
    end

    test "a Tailscale account whose stored credentials are gone refuses the mint" do
      {:ok, account} = Infrastructure.add_provider_account("prv_tailscale", @tailnet_credentials)
      _deleted = Vault.delete(account.credential_secret_id)

      assert Infrastructure.mint_enrolment_token("pac_owned") == {:error, :not_found}
    end
  end

  describe "the agent's credential" do
    test "authenticates its host and nothing else" do
      %{host: host, agent_credential: credential} = enrolled!()
      %{agent_credential: other} = enrolled!("other")

      assert {:ok, %{id: id}} = Infrastructure.authenticate_agent(credential)
      assert id == host.id
      assert {:ok, %{name: "other"}} = Infrastructure.authenticate_agent(other)

      [credential_id, _random] = String.split(credential, ".", parts: 2)

      for wrong <- [credential_id <> ".wrong", "agc_none.x", "no-dot", ""] do
        assert Infrastructure.authenticate_agent(wrong) == {:error, :unauthorized}
      end
    end
  end

  describe "the manifest" do
    test "keeps an environment applied before deploys as it was applied, and a save changes only the memory kept for it" do
      %{host: host} = enrolled!()
      services = ["postgres", "redis", "site"]
      staging = SavedEnvironments.save!("mayor-profile", "staging", %{host_id: host.id, services: services})
      only_site = SavedEnvironments.save!("mayor-profile", "preview", %{host_id: host.id, services: ["site"]})
      SavedEnvironments.save!("cycle", "dev", %{host_id: host.id, services: services})
      for revision <- [staging, only_site], do: DeployWorld.applied_before_deploys!(revision)

      assert {:ok, manifest} = Infrastructure.manifest_for_host(host.id)
      assert [%{"name" => "mayor-profile-staging", "services" => ["postgres", "redis"], "files" => %{"compose.yml" => compose}, "secrets" => secrets}] = manifest.projects
      assert manifest.environment_revision_ids == [staging.id]
      assert manifest.images == ["postgres:17-alpine", "redis:7-alpine"]
      assert manifest.secret_names == ["mayor-profile/staging/POSTGRES_PASSWORD", "mayor-profile/staging/REDIS_PASSWORD"]
      assert Enum.map(secrets, & &1["file"]) == ["secrets/postgres_password", "secrets/redis_password"]
      assert %{"services" => %{"postgres" => _, "redis" => _}} = Jason.decode!(compose)
      assert %{deploys: [], adopted: [], networks: []} = manifest

      {:ok, password} = Infrastructure.agent_secret(host.id, "mayor-profile/staging/POSTGRES_PASSWORD")
      assert byte_size(password) >= 32
      refute compose =~ password

      assert manifest.reserved_memory_mb == 256 + 1920 + 512 + 1920
      assert {:ok, ^manifest} = Infrastructure.manifest_for_host(host.id)
      SavedEnvironments.save!("mayor-profile", "staging", %{host_id: host.id, services: ["postgres"]})
      assert {:ok, saved} = Infrastructure.manifest_for_host(host.id)
      assert saved.reserved_memory_mb == 256 + 1024 + 512 + 1920
      unchanged = ~w(projects deploys adopted networks removals images secret_names environment_revision_ids)a
      assert Map.take(saved, unchanged) == Map.take(manifest, unchanged)
      assert :ok = Infrastructure.generate_passwords(["mayor-profile/staging/POSTGRES_PASSWORD"])
      assert {:ok, ^password} = Infrastructure.agent_secret(host.id, "mayor-profile/staging/POSTGRES_PASSWORD")
      assert Enum.count(event_types(), &(&1 == "infrastructure.host_manifest_rendered")) == 2
    end

    test "a host with nothing to run gets an empty manifest; an unknown host none" do
      %{host: host} = enrolled!()
      assert {:ok, %{projects: [], environment_revision_ids: []}} = Infrastructure.manifest_for_host(host.id)
      assert Infrastructure.manifest_for_host("hst_none") == {:error, {:unknown_host, "hst_none"}}
    end

    test "a host reads only the secrets its manifest names" do
      %{host: host} = enrolled!()
      %{host: other} = enrolled!("other")
      revision = SavedEnvironments.save!("cycle", "dev", %{host_id: other.id, services: ["redis"]})
      DeployWorld.applied_before_deploys!(revision)
      # Not before it was given a manifest that names it.
      assert Infrastructure.agent_secret(other.id, "cycle/dev/REDIS_PASSWORD") == {:error, :not_found}
      {:ok, _manifest} = Infrastructure.manifest_for_host(other.id)

      assert {:ok, _value} = Infrastructure.agent_secret(other.id, "cycle/dev/REDIS_PASSWORD")
      assert Infrastructure.agent_secret(host.id, "cycle/dev/REDIS_PASSWORD") == {:error, :not_found}
      assert Infrastructure.agent_secret(other.id, "cycle/dev/REDIS_URL") == {:error, :not_found}
      assert Infrastructure.agent_secret(other.id, "cycle/dev/NONE") == {:error, :not_found}
      assert Infrastructure.application_secret_value("cycle/dev/NONE") == {:error, :not_found}
    end

    test "a password the store cannot keep is not made" do
      on_exit(fn -> :mnesia.change_table_access_mode(Secret.table(), :read_write) end)
      {:atomic, :ok} = :mnesia.change_table_access_mode(Secret.table(), :read_only)
      assert {:error, _reason} = Infrastructure.generate_passwords(["cycle/dev/REDIS_PASSWORD"])
    end
  end

  describe "reports" do
    setup do
      %{host: host} = enrolled!()
      revision = SavedEnvironments.save!("mayor-profile", "staging", %{host_id: host.id, services: ["postgres"]})
      DeployWorld.applied_before_deploys!(revision)
      {:ok, manifest} = Infrastructure.manifest_for_host(host.id)
      %{host: host, revision: revision, manifest: manifest}
    end

    defp report(manifest, attrs) do
      Map.merge(
        %{
          "status" => "live",
          "host_manifest_id" => manifest.id,
          "services" => %{"mayor-profile-staging/postgres" => "healthy"},
          "machine" => %{"vcpu" => 4, "ram_gb" => 8, "disk_gb" => 60, "cpu_percent" => 3.5, "ram_used_mb" => 900, "disk_used_gb" => 7.2, "gpu" => 1, "label" => "x"},
          "agent_version" => "0.2.0"
        },
        attrs
      )
    end

    defp environment(revision), do: read(fn -> Store.get(Environment, revision.environment_id) end)
    defp reports(host), do: read(fn -> Store.where(HostReport, :host_id, host.id) end)

    test "a live report is a heartbeat, a row and the environment applied; a repeat is a heartbeat only", %{host: host, revision: revision, manifest: manifest} do
      assert {:ok, reported} = Infrastructure.report_host(host.id, report(manifest, %{}))

      assert reported.agent_version == "0.2.0"
      assert is_binary(reported.last_reported_at)

      assert reported.last_report == %{
               "vcpu" => 4,
               "ram_gb" => 8,
               "disk_gb" => 60,
               "cpu_percent" => 3.5,
               "ram_used_mb" => 900,
               "disk_used_gb" => 7.2,
               "services" => %{"mayor-profile-staging/postgres" => "healthy"},
               "status" => "live",
               "host_manifest_id" => manifest.id,
               "deploys" => [],
               "adopted" => [],
               "removals" => []
             }

      assert %{applied_revision_id: applied, status: "live", cause: nil} = environment(revision)
      assert applied == revision.id
      assert [%{status: "live", host_manifest_id: manifest_id}] = reports(host)
      assert manifest_id == manifest.id

      [reported_event] = Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.host_reported"))
      assert reported_event.payload.environment_ids == [revision.environment_id]

      {:ok, again} = Infrastructure.report_host(host.id, report(manifest, %{"machine" => %{"cpu_percent" => 9}}))
      assert again.last_report["cpu_percent"] == 9
      assert length(reports(host)) == 1
      assert Enum.count(event_types(), &(&1 == "infrastructure.host_reported")) == 1
    end

    test "a failed report marks the environment failed with its cause; a later live one clears it", %{host: host, revision: revision, manifest: manifest} do
      {:ok, _host} = Infrastructure.report_host(host.id, report(manifest, %{"status" => "failed", "error" => "pull failed", "services" => %{}}))
      assert %{status: "failed", cause: "pull failed"} = environment(revision)

      {:ok, _host} = Infrastructure.report_host(host.id, report(manifest, %{"status" => "applying", "services" => %{}}))
      assert %{status: "applying"} = environment(revision)

      {:ok, _host} = Infrastructure.report_host(host.id, report(manifest, %{}))
      assert %{status: "live", cause: nil} = environment(revision)
      assert Enum.map(reports(host), & &1.status) == ["failed", "applying", "live"]
    end

    test "a report on no manifest, another host's or an unknown one settles no environment", %{host: host, revision: revision, manifest: manifest} do
      %{host: other} = enrolled!("other")

      {:ok, _host} = Infrastructure.report_host(other.id, report(manifest, %{}))
      {:ok, _host} = Infrastructure.report_host(host.id, report(manifest, %{"host_manifest_id" => nil, "services" => %{}}))
      {:ok, _host} = Infrastructure.report_host(host.id, report(manifest, %{"host_manifest_id" => "hmf_none"}))

      assert %{status: status} = environment(revision)
      refute status == "live"
    end

    test "an environment moved to another host is not settled by the old host's report", %{host: host, revision: revision, manifest: manifest} do
      %{host: other} = enrolled!("other")
      SavedEnvironments.save!("mayor-profile", "staging", %{host_id: other.id, services: ["postgres"]})

      {:ok, _host} = Infrastructure.report_host(host.id, report(manifest, %{}))
      assert %{status: status} = environment(revision)
      refute status == "live"
    end

    test "a report that is not one, or of an unknown host, is refused", %{host: host, manifest: manifest} do
      assert Infrastructure.report_host(host.id, %{"status" => "dancing"}) == {:error, :invalid_report}
      assert Infrastructure.report_host(host.id, report(manifest, %{"services" => %{"a" => 1}})) == {:error, :invalid_report}
      assert Infrastructure.report_host(host.id, report(manifest, %{"services" => []})) == {:error, :invalid_report}
      assert Infrastructure.report_host(host.id, report(manifest, %{"machine" => "big"})) == {:error, :invalid_report}
      assert Infrastructure.report_host("hst_none", report(manifest, %{})) == {:error, {:unknown_host, "hst_none"}}
      assert %{last_reported_at: nil} = read(fn -> Store.get(Host, host.id) end)
    end

    test "a report with atom keys and no version keeps the host's version", %{host: host, manifest: manifest} do
      {:ok, reported} = Infrastructure.report_host(host.id, %{status: "applying", host_manifest_id: manifest.id, services: %{web: "running"}})
      assert reported.agent_version == "0.1.0"
      assert reported.last_report == %{"services" => %{"web" => "running"}, "status" => "applying", "host_manifest_id" => manifest.id, "deploys" => [], "adopted" => [], "removals" => []}
      assert read(fn -> Store.get(HostManifest, manifest.id) end)
    end
  end
end
