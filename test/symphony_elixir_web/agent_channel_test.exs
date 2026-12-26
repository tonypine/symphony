defmodule SymphonyElixirWeb.AgentChannelTest do
  # The agent channel (SymphonyElixirWeb.AgentChannelController): a host enrols with its token, fetches
  # its manifest and its secrets, and reports, as the Go agent (`host_agent/`) does. The shared
  # contract fixtures (`test/support/fixtures/host_agent/`) are what the Go agent's tests decode and
  # emit: the manifest here must equal the fixture, and the fixture's report must be accepted.
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, get: 3, post: 3, put: 3, json_response: 2, response: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias SymphonyElixir.{BuildInfo, ControlToken, DeployWorld, Infrastructure, SavedEnvironments, TicketEvents}
  alias SymphonyElixir.ClaudeCode.Release
  alias SymphonyElixir.GitHubRunners.Runners
  alias SymphonyElixir.Infrastructure.{CommandStream, Entity, Environment, Host, HostManifest, Store}
  alias SymphonyElixir.RemoteRuns.Control
  alias SymphonyElixirWeb.Plugs.AgentCredential

  @endpoint SymphonyElixirWeb.Endpoint
  @contract Path.expand("../support/fixtures/host_agent", __DIR__)

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)

    endpoint_config =
      :symphony_elixir
      |> Application.get_env(SymphonyElixirWeb.Endpoint, [])
      |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64))

    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})
    :ok
  end

  defp contract(name), do: @contract |> Path.join(name) |> File.read!() |> Jason.decode!()

  defp control_token do
    case :persistent_term.get(SymphonyElixirWeb.Plugs.BearerToken, :unresolved) do
      :unresolved -> ControlToken.current()
      token -> token
    end
  end

  defp mint(body) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> control_token())
    |> put_req_header("content-type", "application/json")
    |> post("/api/v1/control/infrastructure/hosts/enrolment_tokens", Jason.encode!(body))
  end

  defp post_json(path, body, credential \\ nil) do
    conn = put_req_header(build_conn(), "content-type", "application/json")
    conn = if credential, do: put_req_header(conn, "authorization", "Bearer " <> credential), else: conn
    post(conn, path, Jason.encode!(body))
  end

  defp from_address(address) do
    {:ok, ip} = address |> String.to_charlist() |> :inet.parse_address()
    %{build_conn() | remote_ip: ip}
  end

  defp post_json_on(conn, path, body), do: conn |> put_req_header("content-type", "application/json") |> post(path, Jason.encode!(body))

  defp agent_get(path, credential, params \\ %{}), do: build_conn() |> put_req_header("authorization", "Bearer " <> credential) |> get(path, params)

  defp enrolled! do
    %{"token" => token} = mint(%{owner_id: "pac_owned"}) |> json_response(200)
    post_json("/agent/enrol", %{token: token, name: "windows-vm", agent_version: "0.1.0"}) |> json_response(200)
  end

  describe "enrolment" do
    test "the cloud-init token trades for the agent's credential once" do
      %{"token" => token, "user_data" => user_data} = mint(%{owner_id: "pac_owned"}) |> json_response(200)
      assert user_data =~ ~s(content: "https://symphony.test/agent")

      assert %{"host_id" => "hst_" <> _id, "agent_credential" => "agc_" <> _rest} = post_json("/agent/enrol", %{token: token, name: "windows-vm"}) |> json_response(200)
      assert %{"error" => %{"code" => "enrolment_token_used"}} = post_json("/agent/enrol", %{token: token, name: "again"}) |> json_response(401)
      assert %{"error" => %{"code" => "invalid_enrolment_token"}} = post_json("/agent/enrol", %{token: "sec_x.y", name: "x"}) |> json_response(401)
      assert %{"error" => %{"code" => "missing_token"}} = post_json("/agent/enrol", %{name: "x"}) |> json_response(422)

      %{"token" => unnamed} = mint(%{owner_id: "pac_owned"}) |> json_response(200)
      assert %{"error" => %{"code" => "missing_name"}} = post_json("/agent/enrol", %{token: unnamed}) |> json_response(422)
    end

    test "a mint carries the caller's address, and says so when it has none" do
      %{"user_data" => user_data} = mint(%{owner_id: "pac_owned", agent_url: "http://192.168.1.20:4000/agent"}) |> json_response(200)
      assert user_data =~ ~s(content: "http://192.168.1.20:4000/agent")

      previous = Application.get_env(:symphony_elixir, :host_agent)
      on_exit(fn -> Application.put_env(:symphony_elixir, :host_agent, previous) end)
      Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: "/nonexistent/tailscale")

      assert %{"error" => %{"code" => "no_agent_url", "message" => message}} = mint(%{owner_id: "pac_owned"}) |> json_response(422)
      assert message =~ "Tailscale"
    end
  end

  describe "an enrolled agent" do
    setup do
      %{"host_id" => host_id, "agent_credential" => credential} = enrolled!()
      %{host_id: host_id, credential: credential}
    end

    test "needs its credential for everything but enrolment and the binary", %{credential: credential} do
      [credential_id, _random] = String.split(credential, ".", parts: 2)

      for headers <- [[], [{"authorization", "Bearer " <> credential_id <> ".wrong"}], [{"authorization", "Basic x"}]] do
        conn = Enum.reduce(headers, build_conn(), fn {key, value}, conn -> put_req_header(conn, key, value) end)
        assert %{"error" => %{"code" => "unauthorized"}} = conn |> get("/agent/manifest") |> json_response(401)
      end

      assert %{"error" => %{"code" => "unauthorized"}} = post_json("/agent/report", %{status: "live"}, "agc_x.y") |> json_response(401)
      assert %{"error" => %{"code" => "unauthorized"}} = build_conn() |> get("/agent/secrets", %{name: "x"}) |> json_response(401)
      assert %{"error" => %{"code" => "unauthorized"}} = build_conn() |> get("/agent/runner/#{String.duplicate("e", 40)}/darwin-arm64") |> json_response(401)
    end

    test "fetches the manifest of the contract, reads its secrets and reports in the contract's shape", %{host_id: host_id, credential: credential} do
      revision = SavedEnvironments.save!("storefront", "staging", %{host_id: host_id, services: ["postgres", "redis"]})
      DeployWorld.applied_before_deploys!(revision)

      manifest = agent_get("/agent/manifest", credential) |> json_response(200)
      assert %{"id" => "hmf_" <> _rest, "projects" => projects} = manifest
      assert projects == contract("manifest.json")["projects"]

      for %{"secrets" => secrets} <- projects, %{"name" => name} <- secrets do
        assert %{"name" => ^name, "value" => value} = agent_get("/agent/secrets", credential, %{name: name}) |> json_response(200)
        assert byte_size(value) >= 32
      end

      assert %{"error" => %{"code" => "not_found"}} = agent_get("/agent/secrets", credential, %{name: "cycle/dev/REDIS_PASSWORD"}) |> json_response(404)
      assert %{"error" => %{"code" => "missing_name"}} = agent_get("/agent/secrets", credential) |> json_response(422)

      report = Map.put(contract("report.json"), "host_manifest_id", manifest["id"])
      assert %{"host_id" => ^host_id, "reported_at" => reported_at, "claude_code" => pin} = post_json("/agent/report", report, credential) |> json_response(200)
      {:ok, reported, _offset} = DateTime.from_iso8601(reported_at)
      read_at = reported |> DateTime.add(-2) |> DateTime.to_iso8601()
      assert %{"services_read_at" => ^read_at, "file_storage" => %{"ready" => true, "room_gb" => 42}} = Store.read(fn -> Store.get(Host, host_id) end).last_report
      # The answer names the Claude Code Symphony pins for the platform the host reported.
      {:ok, pinned} = Release.for_platform("linux-amd64")
      assert pin == %{"version" => pinned.version, "platform" => "linux-amd64", "sha256" => pinned.sha256}

      assert [%{applied_revision_id: applied, status: "live"}] = Store.read(fn -> Store.where(Environment, :host_id, host_id) end)
      assert is_binary(applied)
      # The agent's build: the SHA-256 of its program and the architecture it was built for.
      assert %{agent_digest: "5f2b" <> _rest, agent_arch: "amd64"} = Store.read(fn -> Store.get(Host, host_id) end)

      hosts = build_conn() |> get("/api/v1/infrastructure/hosts") |> json_response(200)
      assert [%{"last_report" => %{"services" => %{"storefront-staging/postgres" => "healthy"}, "vcpu" => 4}}] = hosts["hosts"]
      assert [%{"last_report" => %{"capacity" => %{"host_kind" => "linux", "slots_total" => _total, "slots_used" => _used, "capabilities" => %{"node" => "24"}}}}] = hosts["hosts"]
      assert [%{"last_report" => %{"capacity" => %{"platform" => "linux-amd64", "run_images" => ["ghcr.io/tonypine/symphony-run:" <> _tree]}}}] = hosts["hosts"]
      assert [%{"last_report" => %{"vm_platform" => "hyperv", "capacity" => %{"capabilities" => %{"android-emulator" => "kvm"}}}}] = hosts["hosts"]

      assert [
               %{
                 "last_report" => %{"unclosed_passes" => [%{"pass_id" => "run-gone", "holds_desktop" => true}, %{"pass_id" => "run-unchecked.qa-base"}, %{"state" => "gone"}]},
                 "status" => "Desktop held: QA (pid 7, " <> _path
               }
             ] = hosts["hosts"]

      assert [%{"last_report" => %{"contents" => %{"projects" => [%{"name" => "by-hand"}, %{"containers" => 2, "volumes" => [_postgres, _redis]}]}}}] = hosts["hosts"]

      # What holds its places, and the memory it has left.
      assert [%{"last_report" => %{"capacity" => %{"sandboxes" => ["mayor-profile-SY-1"], "memory_available_mb" => 5120, "places_by_runs" => true}}}] = hosts["hosts"]

      # The answer carries the limits a person set on the host, from then on.
      refute Map.has_key?(post_json("/agent/report", report, credential) |> json_response(200), "vm_limits")
      {:ok, _host} = Infrastructure.change_host_limits(host_id, %{"tickets" => 1})
      assert %{"vm_limits" => %{"tickets" => 1, "places" => places}} = post_json("/agent/report", report, credential) |> json_response(200)
      assert is_integer(places)

      odd_platform = put_in(report, ["machine", "vm_platform"], "virtualbox")
      assert %{"host_id" => ^host_id} = post_json("/agent/report", odd_platform, credential) |> json_response(200)
      refute Map.has_key?(Store.read(fn -> Store.get(Host, host_id) end).last_report, "vm_platform")

      # A platform that is not one of its kind's is left out, as are run images that are not text.
      macos_platform = put_in(report, ["capacity", "platform"], "darwin-arm64") |> put_in(["capacity", "run_images"], [7, "ghcr.io/tonypine/symphony-run:x"])
      assert %{"host_id" => ^host_id} = post_json("/agent/report", macos_platform, credential) |> json_response(200)
      assert %{last_report: %{"capacity" => capacity}} = Store.read(fn -> Store.get(Host, host_id) end)
      refute Map.has_key?(capacity, "platform")
      assert capacity["run_images"] == ["ghcr.io/tonypine/symphony-run:x"]

      assert capacity["claude_code"] == %{
               "version" => "2.1.337",
               "state" => "retrying",
               "error" => "downloading Claude Code 2.1.337 for linux-amd64: GET claude: 503 Service Unavailable",
               "next_attempt_at" => "2026-12-08T10:00:30Z"
             }

      # A host with no platform Symphony pins Claude Code for is answered none.
      assert %{"claude_code" => nil} = post_json("/agent/report", macos_platform, credential) |> json_response(200)

      # A Claude Code status that is not one is left out; what is not text in one is dropped.
      for odd <- [%{"version" => "2.1.337", "state" => "lost"}, %{"state" => "ready"}, "ready"] do
        odd_status = put_in(report, ["capacity", "claude_code"], odd)
        assert %{"host_id" => ^host_id} = post_json("/agent/report", odd_status, credential) |> json_response(200)
        assert %{last_report: %{"capacity" => capacity}} = Store.read(fn -> Store.get(Host, host_id) end)
        refute Map.has_key?(capacity, "claude_code")
      end

      ready = put_in(report, ["capacity", "claude_code"], %{"version" => "2.1.337", "state" => "ready", "error" => 9})
      assert %{"host_id" => ^host_id} = post_json("/agent/report", ready, credential) |> json_response(200)
      assert %{last_report: %{"capacity" => %{"claude_code" => %{"version" => "2.1.337", "state" => "ready"} = status}}} = Store.read(fn -> Store.get(Host, host_id) end)
      refute Map.has_key?(status, "error")

      odd_capacity = Map.put(report, "capacity", %{"host_kind" => "windows", "slots_total" => 2, "slots_used" => 0})
      assert %{"host_id" => ^host_id} = post_json("/agent/report", odd_capacity, credential) |> json_response(200)
      assert %{last_report: last_report} = Store.read(fn -> Store.get(Host, host_id) end)
      refute Map.has_key?(last_report, "capacity")

      assert %{"error" => %{"code" => "invalid_report"}} = post_json("/agent/report", %{status: "dancing"}, credential) |> json_response(422)
    end

    test "a run's secrets: only the names its spec gives, for the host it is placed on", %{host_id: host_id, credential: credential} do
      manifest = %{"version" => 5, "toolchain" => %{"secrets" => ["DATABASE_URL"], "tests" => [%{"run" => "x", "secrets" => ["API_KEY"]}]}}
      ticket = %{repo_key: "web", issue_id: "issue-1"}
      spec = %{run_id: "run-1", host_id: host_id, ticket: ticket, credentials: ["CLAUDE_CODE_OAUTH_TOKEN"], manifest: manifest}
      :ok = RunStore.put_run_spec("run-1", spec)
      :ok = RunStore.put_run_spec("run-2", %{spec | run_id: "run-2", host_id: "hst_other"})

      for name <- ~w(CLAUDE_CODE_OAUTH_TOKEN DATABASE_URL API_KEY OTHER), do: {:ok, _id} = Infrastructure.put_secret("application_secret", "web/#{name}", "test-#{name}")

      for name <- ~w(CLAUDE_CODE_OAUTH_TOKEN DATABASE_URL API_KEY) do
        value = "test-#{name}"
        assert %{"name" => ^name, "value" => ^value} = agent_get("/agent/secrets", credential, %{name: name, run_id: "run-1"}) |> json_response(200)
      end

      assert %{"error" => %{"code" => "not_found"}} = agent_get("/agent/secrets", credential, %{name: "OTHER", run_id: "run-1"}) |> json_response(404)
      assert %{"error" => %{"code" => "not_found"}} = agent_get("/agent/secrets", credential, %{name: "API_KEY", run_id: "run-2"}) |> json_response(404)
      assert %{"error" => %{"code" => "not_found"}} = agent_get("/agent/secrets", credential, %{name: "API_KEY", run_id: "run-9"}) |> json_response(404)

      :ok = RunStore.put_run_spec("run-3", %{spec | run_id: "run-3", credentials: ["UNSET"], manifest: %{"version" => 5}})
      assert %{"error" => %{"code" => "not_found"}} = agent_get("/agent/secrets", credential, %{name: "UNSET", run_id: "run-3"}) |> json_response(404)
    end

    test "a run's credential the repository has none of is Symphony's own; a manifest secret never is", %{host_id: host_id, credential: credential} do
      manifest = %{"version" => 5, "toolchain" => %{"secrets" => ["DATABASE_URL"]}}
      ticket = %{repo_key: "web", issue_id: "issue-1"}
      spec = %{run_id: "run-1", host_id: host_id, ticket: ticket, credentials: ["CLAUDE_CODE_OAUTH_TOKEN"], manifest: manifest}
      :ok = RunStore.put_run_spec("run-1", spec)
      for name <- ~w(CLAUDE_CODE_OAUTH_TOKEN DATABASE_URL), do: {:ok, _id} = Infrastructure.put_secret("application_secret", "@symphony/#{name}", "test-shared-#{name}")

      assert %{"value" => "test-shared-CLAUDE_CODE_OAUTH_TOKEN"} = agent_get("/agent/secrets", credential, %{name: "CLAUDE_CODE_OAUTH_TOKEN", run_id: "run-1"}) |> json_response(200)
      assert %{"error" => %{"code" => "not_found"}} = agent_get("/agent/secrets", credential, %{name: "DATABASE_URL", run_id: "run-1"}) |> json_response(404)

      # The repository's own comes first.
      {:ok, _id} = Infrastructure.put_secret("application_secret", "web/CLAUDE_CODE_OAUTH_TOKEN", "test-web-token")
      assert %{"value" => "test-web-token"} = agent_get("/agent/secrets", credential, %{name: "CLAUDE_CODE_OAUTH_TOKEN", run_id: "run-1"}) |> json_response(200)
    end

    test "the Claude token of a run that names it is the one Connect Claude stored, after the repository's own", %{host_id: host_id, credential: credential} do
      ticket = %{repo_key: "web", issue_id: "issue-1"}
      spec = %{run_id: "run-1", host_id: host_id, ticket: ticket, credentials: ["CLAUDE_CODE_OAUTH_TOKEN"], manifest: %{"version" => 5}}
      :ok = RunStore.put_run_spec("run-1", spec)
      :ok = RunStore.put_run_spec("run-2", %{spec | run_id: "run-2", host_id: "hst_other"})
      :ok = RunStore.put_run_spec("run-3", %{spec | run_id: "run-3", credentials: []})
      ask = fn run_id -> agent_get("/agent/secrets", credential, %{name: "CLAUDE_CODE_OAUTH_TOKEN", run_id: run_id}) end

      # Not connected: no token.
      assert %{"error" => %{"code" => "not_found"}} = json_response(ask.("run-1"), 404)

      {:ok, %{connected: true}} = Infrastructure.put_claude_token("sk-ant-oat01-fake")
      assert %{"name" => "CLAUDE_CODE_OAUTH_TOKEN", "value" => "sk-ant-oat01-fake"} = json_response(ask.("run-1"), 200)

      # Reconnected: the new one.
      {:ok, %{connected: true}} = Infrastructure.put_claude_token("sk-ant-oat01-fake-2")
      assert %{"value" => "sk-ant-oat01-fake-2"} = json_response(ask.("run-1"), 200)

      # A run on another host, a run that does not name it, and an unknown run get nothing.
      assert %{"error" => %{"code" => "not_found"}} = json_response(ask.("run-2"), 404)
      assert %{"error" => %{"code" => "not_found"}} = json_response(ask.("run-3"), 404)
      assert %{"error" => %{"code" => "not_found"}} = json_response(ask.("run-9"), 404)

      # The repository's own secret wins over the connection.
      {:ok, _id} = Infrastructure.put_secret("application_secret", "web/CLAUDE_CODE_OAUTH_TOKEN", "test-web-token")
      assert %{"value" => "test-web-token"} = json_response(ask.("run-1"), 200)

      # Disconnected: only the repository's own is left.
      :ok = Infrastructure.disconnect_claude()
      assert %{"value" => "test-web-token"} = json_response(ask.("run-1"), 200)
    end

    test "the image pull credential: only for a run on the run image placed on the host, never its value elsewhere", %{host_id: host_id, credential: credential} do
      ticket = %{repo_key: "web", issue_id: "issue-1"}
      image = BuildInfo.run_image_repository() <> ":" <> String.duplicate("c", 40)
      spec = %{run_id: "run-1", host_id: host_id, ticket: ticket, image: image, credentials: ["image-pull:ghcr.io"]}
      :ok = RunStore.put_run_spec("run-1", spec)
      :ok = RunStore.put_run_spec("run-2", %{spec | run_id: "run-2", host_id: "hst_other"})
      :ok = RunStore.put_run_spec("run-3", %{spec | run_id: "run-3", image: "postgres:16"})
      :ok = RunStore.put_run_spec("run-4", %{spec | run_id: "run-4", image: nil})

      assert %{"error" => %{"code" => "no_pull_credential"}} = agent_get("/agent/image_pull_credential", credential, %{run_id: "run-1"}) |> json_response(404)
      assert :ok = Infrastructure.put_image_pull_credential("puller", "fake-pull-token")

      assert %{"username" => "puller", "token" => "fake-pull-token", "set_at" => set_at} =
               agent_get("/agent/image_pull_credential", credential, %{run_id: "run-1"}) |> json_response(200)

      # ghcr refused it: it is handed out no more until a person replaces it.
      assert %{"error" => %{"code" => "not_found"}} = post_json("/agent/image_pull_credential/refused", %{run_id: "run-9", set_at: set_at}, credential) |> json_response(404)
      assert %{"error" => %{"code" => "missing_run_id"}} = post_json("/agent/image_pull_credential/refused", %{run_id: "run-1"}, credential) |> json_response(422)
      assert %{"refused" => true} = post_json("/agent/image_pull_credential/refused", %{run_id: "run-1", set_at: set_at}, credential) |> json_response(200)
      assert %{"error" => %{"code" => "pull_credential_refused"}} = agent_get("/agent/image_pull_credential", credential, %{run_id: "run-1"}) |> json_response(409)
      assert :ok = Infrastructure.put_image_pull_credential("puller", "fake-pull-token")
      assert %{"token" => "fake-pull-token"} = agent_get("/agent/image_pull_credential", credential, %{run_id: "run-1"}) |> json_response(200)

      # A store that is not up yet is asked again; one that can't be read is the answer, and why.
      :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, SymphonyElixir.Infrastructure.Secrets.Store)
      unstarted = agent_get("/agent/image_pull_credential", credential, %{run_id: "run-1"})
      {:ok, _store} = Supervisor.restart_child(SymphonyElixir.Supervisor, SymphonyElixir.Infrastructure.Secrets.Store)
      assert %{"error" => %{"message" => "Symphony's secret store isn't running."}} = json_response(unstarted, 503)
      SymphonyElixir.TestSupport.unreadable_secrets!()
      assert %{"error" => %{"message" => "Symphony can't read its saved secrets."}} = agent_get("/agent/image_pull_credential", credential, %{run_id: "run-1"}) |> json_response(409)

      for run_id <- ~w(run-2 run-3 run-4 run-9) do
        assert %{"error" => %{"code" => "not_found"}} = agent_get("/agent/image_pull_credential", credential, %{run_id: run_id}) |> json_response(404)
      end

      assert %{"error" => %{"code" => "missing_run_id"}} = agent_get("/agent/image_pull_credential", credential) |> json_response(422)
      assert %{"error" => %{"code" => "unauthorized"}} = build_conn() |> get("/agent/image_pull_credential", %{run_id: "run-1"}) |> json_response(401)
      # A run naming it as a credential never gets it: it is the host's, for a pull.
      assert %{"error" => %{"code" => "not_found"}} = agent_get("/agent/secrets", credential, %{name: "image-pull:ghcr.io", run_id: "run-1"}) |> json_response(404)
    end

    test "a report from an agent started since it declined a start permanently ends the host's refusal of runs", %{host_id: host_id, credential: credential} do
      report = %{"status" => "live", "services" => %{}, "machine" => %{}, "agent_started_at" => "2026-12-08T09:00:00Z"}
      assert %{"host_id" => ^host_id} = post_json("/agent/report", report, credential) |> json_response(200)
      :ok = Infrastructure.refuse_run_starts(host_id, "run-1", "2026-12-08T09:00:00Z", "this host has no runner cache")

      assert %{"host_id" => ^host_id} = post_json("/agent/report", report, credential) |> json_response(200)
      assert Infrastructure.run_start_refusal(Store.read(fn -> Store.get(Host, host_id) end)) == "this host has no runner cache"

      restarted = %{report | "agent_started_at" => "2026-12-08T10:00:00Z"}
      assert %{"host_id" => ^host_id} = post_json("/agent/report", restarted, credential) |> json_response(200)
      assert Infrastructure.run_start_refusal(Store.read(fn -> Store.get(Host, host_id) end)) == nil
    end

    test "a GitHub runner's configuration goes to the host it starts on, and why there is none", %{host_id: host_id, credential: credential} do
      bin = Path.join(System.tmp_dir!(), "gh-#{System.unique_integer([:positive])}")
      File.mkdir_p!(bin)
      path = System.get_env("PATH")
      System.put_env("PATH", bin <> ":" <> path)
      on_exit(fn -> System.put_env("PATH", path) end)

      answer = fn script ->
        File.write!(Path.join(bin, "gh"), "#!/bin/sh\n" <> script)
        File.chmod!(Path.join(bin, "gh"), 0o755)
      end

      :ok = Runners.start(host_id, %{key: "web", github: "acme/web"}, ["symphony-linux"], DateTime.utc_now())
      [%{id: id}] = Runners.list_unended()

      answer.("echo 'gh: Forbidden (HTTP 403)'; exit 1\n")
      assert %{"error" => %{"code" => "registration", "message" => "GitHub refused it" <> _rest}} = agent_get("/agent/github_runners/#{id}/configuration", credential) |> json_response(502)

      answer.(~s(echo '{"runner": {"id": 7}, "encoded_jit_config": "jit"}'\n))
      assert agent_get("/agent/github_runners/#{id}/configuration", credential) |> json_response(200) == %{"configuration" => "jit"}
      assert agent_get("/agent/github_runners/rnr_none/configuration", credential) |> json_response(404)
    end

    test "a manifest the store cannot keep is a refusal", %{host_id: host_id, credential: credential} do
      SavedEnvironments.save!("cycle", "dev", %{host_id: host_id, services: ["redis"]})
      table = HostManifest.table()
      on_exit(fn -> :mnesia.change_table_access_mode(table, :read_write) end)
      {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_only)

      assert %{"error" => %{"code" => _code}} = agent_get("/agent/manifest", credential) |> json_response(422)
    end
  end

  test "the plug takes no options" do
    assert AgentCredential.init([]) == []
  end

  describe "a machine" do
    setup do
      {:ok, %{code: code}} = Infrastructure.mint_pairing_code("pac_owned")
      pairing = %{code: code, name: "tony-pc", agent_version: "0.3.0", cpu_cores: 16, memory_gb: 32, disk_free_gb: 400}

      assert %{"host_id" => machine_id, "agent_credential" => credential, "vm_settings" => %{"current" => nil, "suggested" => suggested}} =
               from_address("100.64.1.1") |> post_json_on("/agent/pairing", pairing) |> json_response(200)

      assert suggested == %{"cpu_cores" => 8, "memory_gb" => 16, "disk_gb" => 100}
      %{machine_id: machine_id, credential: credential}
    end

    test "pairs once with its code; a used, wrong or missing code is refused, and the sixth wrong one from an address", %{} do
      {:ok, %{code: code}} = Infrastructure.mint_pairing_code("pac_owned")
      pairing = %{code: code, name: "lab-pc", cpu_cores: 8, memory_gb: 16, disk_free_gb: 200}
      assert %{"agent_credential" => _credential} = from_address("100.64.1.2") |> post_json_on("/agent/pairing", pairing) |> json_response(200)
      assert %{"error" => %{"code" => "used"}} = from_address("100.64.1.2") |> post_json_on("/agent/pairing", pairing) |> json_response(401)
      assert %{"error" => %{"code" => "missing_code"}} = from_address("100.64.1.2") |> post_json_on("/agent/pairing", %{name: "x"}) |> json_response(422)

      {:ok, %{code: fresh}} = Infrastructure.mint_pairing_code("pac_owned")
      assert %{"error" => %{"code" => "missing_name"}} = from_address("100.64.1.4") |> post_json_on("/agent/pairing", %{code: fresh}) |> json_response(422)

      for _attempt <- 1..5 do
        assert %{"error" => %{"code" => "unknown", "message" => "Symphony knows no such code."}} =
                 from_address("100.64.1.3") |> post_json_on("/agent/pairing", %{pairing | code: "AAAA-AAAA"}) |> json_response(401)
      end

      assert %{"error" => %{"code" => "too_many_attempts"}} = from_address("100.64.1.3") |> post_json_on("/agent/pairing", %{pairing | code: "AAAA-AAAA"}) |> json_response(429)
    end

    test "behind Tailscale Serve, wrong codes count against the machine that sent them, not every caller of the loopback", %{} do
      {:ok, %{code: code}} = Infrastructure.mint_pairing_code("pac_owned")
      pairing = %{code: "AAAA-AAAA", name: "guess-pc", cpu_cores: 8, memory_gb: 16, disk_free_gb: 200}
      served = fn tailnet_address -> "127.0.0.1" |> from_address() |> put_req_header("x-forwarded-for", "10.0.0.9, " <> tailnet_address) end

      for _attempt <- 1..5, do: served.("100.64.2.1") |> post_json_on("/agent/pairing", pairing) |> json_response(401)
      assert %{"error" => %{"code" => "too_many_attempts"}} = served.("100.64.2.1") |> post_json_on("/agent/pairing", pairing) |> json_response(429)

      ipv6_served = "::1" |> from_address() |> put_req_header("x-forwarded-for", "100.64.2.2")
      assert %{"agent_credential" => _credential} = ipv6_served |> post_json_on("/agent/pairing", %{pairing | code: code}) |> json_response(200)
    end

    test "changes its host VM's settings from its page, through the one write path", %{machine_id: machine_id, credential: credential} do
      put_settings = fn body ->
        build_conn()
        |> put_req_header("authorization", "Bearer " <> credential)
        |> put_req_header("content-type", "application/json")
        |> put("/agent/vm_settings", Jason.encode!(body))
      end

      assert %{"vm_settings" => %{"current" => %{"cpu_cores" => 4, "memory_gb" => 8, "disk_gb" => 100}}} =
               put_settings.(%{cpu_cores: 4, memory_gb: 8, disk_gb: 100}) |> json_response(200)

      assert %{"error" => %{"code" => "invalid_settings", "message" => "CPU cores must be from 1 to 14."}} =
               put_settings.(%{cpu_cores: 15, memory_gb: 8, disk_gb: 100}) |> json_response(422)

      assert [%{payload: %{action: "change_host_vm_settings", by: "machine_page", host_id: ^machine_id}}] = Enum.filter(Infrastructure.events(), &(&1.type == "person.action"))

      # Its report's answer carries them back.
      report = %{status: "live", services: %{}, machine: %{vcpu: 16, ram_gb: 32, disk_free_gb: 400}}

      assert %{"vm_settings" => %{"current" => %{"cpu_cores" => 4}}} =
               "/agent/report" |> post_json(report, credential) |> json_response(200)

      %{"agent_credential" => host_credential} = enrolled!()

      assert %{"error" => %{"code" => "not_a_machine"}} =
               build_conn() |> put_req_header("authorization", "Bearer " <> host_credential) |> put("/agent/vm_settings", %{}) |> json_response(422)
    end

    test "a Mac that takes runs reads the Claude Code to fetch in its report's answer, and starts the runs that waited once it holds it", %{credential: credential} do
      # What the Mac's own agent reports: a machine's report with the capacity of its tickets' VMs.
      capacity = %{host_kind: "macos", slots_total: 2, slots_used: 0, platform: "darwin-arm64", places_by_runs: true}
      machine = %{vcpu: 16, ram_gb: 32, disk_free_gb: 400}
      report = %{status: "live", services: %{}, machine: machine, agent_arch: "darwin-arm64", capacity: capacity}
      told_of_the_queue!()

      {:ok, pin} = Release.for_platform("darwin-arm64")
      assert %{"claude_code" => answered, "job_vm" => %{}} = post_json("/agent/report", report, credential) |> json_response(200)
      assert answered == %{"version" => pin.version, "platform" => pin.platform, "sha256" => pin.sha256}
      refute_received :queue_changed

      ready = put_in(report, [:capacity, :claude_code], %{version: pin.version, state: "ready"})
      post_json("/agent/report", ready, credential) |> json_response(200)
      assert_received :queue_changed
    end

    test "a Mac reads what its job VM is made with in each report's answer; any other machine reads none", %{machine_id: machine_id, credential: credential} do
      report = %{status: "live", services: %{}, machine: %{vcpu: 16, ram_gb: 32, disk_free_gb: 400}}

      assert %{"host_id" => ^machine_id, "job_vm" => nil} = "/agent/report" |> post_json(Map.put(report, :agent_arch, "windows-amd64"), credential) |> json_response(200)
      assert Infrastructure.job_vm_settings(machine_id) == nil

      assert %{"job_vm" => %{"cpu" => 8, "memory_mb" => 6144, "slots" => 1}, "job_vm_keep" => []} =
               "/agent/report" |> post_json(Map.put(report, :agent_arch, "darwin-arm64"), credential) |> json_response(200)

      # The answer names the repository whose job VM the Mac keeps: the one a runner of its is for.
      :ok = Runners.start(machine_id, %{key: "web", github: "acme/web"}, ["self-hosted", "symphony-macos"], DateTime.utc_now())
      assert %{"job_vm_keep" => ["web"]} = "/agent/report" |> post_json(Map.put(report, :agent_arch, "darwin-arm64"), credential) |> json_response(200)

      # An answer that named none would have the Mac delete that job VM: while the runners can't be read the report
      # is refused.
      ask = fn ->
        refused = "/agent/report" |> post_json(Map.put(report, :agent_arch, "darwin-arm64"), credential) |> json_response(503)
        configuration = "/agent/github_runners/rnr_1/configuration" |> agent_get(credential) |> json_response(503)
        send(self(), {:refused, refused, configuration})
      end

      ExUnit.CaptureLog.capture_log(fn -> run_store_table_unreadable(:symphony_infrastructure_runners, ask) end)
      unread = %{"error" => %{"code" => "github_runners_unreadable", "message" => "Symphony could not read its GitHub runners."}}
      assert_received {:refused, ^unread, ^unread}
      assert %{"job_vm_keep" => ["web"]} = "/agent/report" |> post_json(Map.put(report, :agent_arch, "darwin-arm64"), credential) |> json_response(200)

      # A host's answer has no job VM, and Symphony reads none of a host or of one it does not know.
      %{"host_id" => host_id, "agent_credential" => host_credential} = enrolled!()
      refute "/agent/report" |> post_json(Map.put(report, :agent_arch, "darwin-arm64"), host_credential) |> json_response(200) |> Map.has_key?("job_vm")
      assert Infrastructure.job_vm_settings(host_id) == nil
      assert Infrastructure.job_vm_settings("hst_none") == nil
    end

    test "asks for its host VM's cloud-init, and reads the VM back with each report", %{machine_id: machine_id, credential: credential} do
      report = %{status: "live", services: %{}, machine: %{vcpu: 12}, host_vm: %{state: "Off"}}
      assert %{"host_id" => ^machine_id, "host_vm" => nil} = post_json("/agent/report", report, credential) |> json_response(200)

      assert %{"host_id" => host_id, "user_data" => "#cloud-config\n" <> _rest, "allowed" => true} =
               post_json("/agent/host_vm/enrolment", %{agent_url: "http://192.168.1.20:4000/agent"}, credential) |> json_response(200)

      assert %{"host_vm" => %{"host_id" => ^host_id, "name" => "symphony-host", "status" => nil}} = post_json("/agent/report", report, credential) |> json_response(200)

      hosts = build_conn() |> get("/api/v1/infrastructure/hosts") |> json_response(200)
      assert %{"kind" => "machine", "status" => nil} = Enum.find(hosts["hosts"], &(&1["id"] == machine_id))
      assert %{"machine_id" => ^machine_id, "kind" => "host", "recovery" => nil} = Enum.find(hosts["hosts"], &(&1["id"] == host_id))
    end

    @tag :tmp_dir
    test "a Windows machine reads which installer it keeps to uninstall with", %{credential: credential, tmp_dir: tmp_dir} do
      previous = Application.get_env(:symphony_elixir, :host_agent)
      on_exit(fn -> Application.put_env(:symphony_elixir, :host_agent, previous) end)
      Application.put_env(:symphony_elixir, :host_agent, Keyword.put(previous || [], :binary_dir, tmp_dir))
      digest = fn arch -> post_json("/agent/report", %{status: "live", services: %{}, machine: %{}, agent_arch: arch}, credential) |> json_response(200) |> Map.fetch!("installer_sha256") end

      assert digest.("windows-amd64") == nil
      File.write!(Path.join(tmp_dir, "symphony-agent-installer-windows-amd64.exe"), "MZ")
      assert digest.("windows-amd64") == Base.encode16(:crypto.hash(:sha256, "MZ"), case: :lower)
      assert digest.("darwin-arm64") == nil
    end

    test "a Mac's machine asks for the script that provisions its macOS host VM", %{credential: credential} do
      assert %{"user_data" => "#!/bin/sh\n" <> script, "set_up" => "#!/bin/sh\n" <> set_up} =
               post_json("/agent/host_vm/enrolment", %{platform: "macos", agent_url: "http://192.168.64.1:4000/agent"}, credential) |> json_response(200)

      assert script =~ "printf '%s' 'http://192.168.64.1:4000/agent' > /etc/symphony-agent/url\n"
      assert set_up =~ "printf '%s' 'http://192.168.64.1:4000/agent' > /etc/symphony-agent/url\n"
    end

    # The way in of a person's SSH session: the script's key, the VM's own report of its host key, and
    # the control API's answer to `symphony host ssh`, which no token-less caller gets.
    test "a Mac's host VM is reached over SSH once its agent reports its host key", %{credential: credential} do
      path = "/api/v1/control/infrastructure/hosts/ssh_sessions"
      as_operator = fn path, body -> post_json(path, body, control_token()) end
      %{"host_id" => host_id, "user_data" => script} = post_json("/agent/host_vm/enrolment", %{platform: "macos"}, credential) |> json_response(200)
      [_, public_key] = Regex.run(~r/provision-operator -authorized-key '([^']+)'/, script)
      [_, token] = Regex.run(~r{printf '%s' '([^']+)' > /etc/symphony-agent/enrolment-token}, script)
      post_json("/agent/report", contract("machine_report.json"), credential) |> json_response(200)

      %{"agent_credential" => vm} = post_json("/agent/enrol", %{token: token, name: "symphony-host", agent_version: "0.3.0"}) |> json_response(200)
      # A VM whose agent has run is erased only for the recreate Symphony asks for now.
      late = %{platform: "macos", making: "recreate", step_id: "vms_old"}
      kept = post_json("/agent/host_vm/enrolment", late, credential) |> json_response(409)
      assert %{"code" => "keep_host_vm", "message" => "The host VM is kept: Symphony no longer asks" <> _rest} = kept["error"]
      access = %{provisioned: true, authorized_key: public_key, host_key: "ssh-ed25519 AAAAhost"}
      report = %{status: "live", services: %{}, machine: %{}, agent_version: "0.3.0", agent_arch: "darwin-arm64"}

      post_json("/agent/report", report, vm) |> json_response(200)
      body = %{host: "symphony-host", command: "sudo -n id -u", person: "tony"}
      assert %{"error" => %{"code" => "operator_session_refused", "message" => message}} = as_operator.(path, body) |> json_response(422)
      assert message =~ "recreate it"

      post_json("/agent/report", Map.put(report, :operator_access, access), vm) |> json_response(200)
      assert post_json(path, body, "wrong") |> json_response(401)
      answer = as_operator.(path, body) |> json_response(200)

      assert %{"session_id" => session_id, "host_id" => ^host_id, "address" => "192.168.231.10", "user" => "symphony-operator", "host_key" => "ssh-ed25519 AAAAhost", "key_file" => key_file} = answer
      assert File.read!(key_file) =~ "PRIVATE KEY"
      refute inspect(answer) =~ "PRIVATE KEY"

      assert %{"error" => %{"message" => "The exit status isn't valid."}} = as_operator.("#{path}/#{session_id}/end", %{exit_status: "0"}) |> json_response(422)
      assert as_operator.("#{path}/#{session_id}/end", %{exit_status: 0}) |> json_response(200) == %{"ok" => true}
      read = fn token -> build_conn() |> put_req_header("authorization", "Bearer " <> token) |> get(path) end
      assert %{"sessions" => [%{"session_id" => ^session_id, "person" => "tony", "command" => "sudo -n id -u", "exit_status" => 0}]} = read.(control_token()) |> json_response(200)
      assert read.("wrong") |> json_response(401)
      assert as_operator.("#{path}/ssh_none/end", %{exit_status: 0}) |> json_response(404)
      assert as_operator.(path, %{host: "symphony-host", person: "tony"}) |> json_response(200)
      assert %{"error" => %{"message" => "The command isn't valid."}} = as_operator.(path, %{body | command: 3}) |> json_response(422)
      assert as_operator.(path, %{person: "tony"}) |> json_response(422)
    end

    test "the contract machine report is accepted, its host VM kept and its failed restart recorded", %{machine_id: machine_id, credential: credential} do
      {:ok, %{host: host_vm}} = Infrastructure.enrol_host_vm(machine_id)
      {:ok, _} = Infrastructure.recover_host_vm(host_vm.id, :restart, "director")
      assert %{"host_id" => ^machine_id} = post_json("/agent/report", contract("machine_report.json"), credential) |> json_response(200)
      hosts = build_conn() |> get("/api/v1/infrastructure/hosts") |> json_response(200)

      assert %{"last_report" => %{"host_vm" => %{"state" => "Running", "guest_reachable" => true, "address" => "192.168.231.10"} = kept}} =
               Enum.find(hosts["hosts"], &(&1["id"] == machine_id))

      refute Map.has_key?(kept, "last_command")
      assert %{"status" => "Restart failed"} = Enum.find(hosts["hosts"], &(&1["id"] == host_vm.id))
    end

    test "with several host VMs, the agent reads each one's, asks for one by its host or name, and changes one by its host", context do
      %{machine_id: machine_id, credential: credential} = context
      {:ok, %{host: first}} = Infrastructure.enrol_host_vm(machine_id)
      second = Entity.new(Host, %{name: "android", kind: "host", machine_id: machine_id, vm_name: "android", vm_address: "192.168.231.11", enrolled_at: "2026-12-17T09:00:00Z"}, DateTime.utc_now())
      {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(Host, second), []} end)

      report = "machine_report.json" |> contract() |> put_in(["machine", "disk_free_gb"], 400)
      vms = for {vm, host} <- Enum.zip(report["host_vms"], [first, second]), do: Map.put(vm, "host_id", host.id)
      answer = post_json("/agent/report", %{report | "host_vm" => hd(vms), "host_vms" => vms}, credential) |> json_response(200)
      {first_id, second_id} = {first.id, second.id}

      assert [
               %{"host_id" => ^first_id, "name" => "symphony-host", "address" => nil, "vm_settings" => %{"current" => nil}},
               %{"host_id" => ^second_id, "name" => "android", "address" => "192.168.231.11", "vm_settings" => %{"limits" => _limits}}
             ] = answer["host_vms"]

      # The first one alone, as an agent from before several reads it.
      assert %{"host_id" => ^first_id} = answer["host_vm"]

      hosts = build_conn() |> get("/api/v1/infrastructure/hosts") |> json_response(200)
      machine = Enum.find(hosts["hosts"], &(&1["id"] == machine_id))
      assert [%{"state" => "Running"} = kept, %{"state" => "Off", "stopped" => true}] = machine["last_report"]["host_vms"]
      refute Map.has_key?(kept, "last_command")

      ask = fn vm -> post_json("/agent/host_vm/enrolment", Map.merge(%{agent_url: "http://192.168.1.20:4000/agent", making: "create"}, vm), credential) end
      assert %{"error" => %{"code" => "name_the_vm"}} = ask.(%{}) |> json_response(422)
      assert %{"host_id" => ^second_id} = ask.(%{name: "android"}) |> json_response(200)
      assert %{"host_id" => ^second_id} = ask.(%{host_id: second_id}) |> json_response(200)

      change = fn vm ->
        build_conn()
        |> put_req_header("authorization", "Bearer " <> credential)
        |> put_req_header("content-type", "application/json")
        |> put("/agent/vm_settings", Jason.encode!(Map.merge(%{cpu_cores: 4, memory_gb: 8, disk_gb: 100}, vm)))
      end

      assert %{"error" => %{"code" => "name_the_vm"}} = change.(%{}) |> json_response(422)
      assert %{"error" => %{"code" => "unknown_host"}} = change.(%{host_id: "hst_another_machines"}) |> json_response(422)
      assert %{"vm_settings" => %{"current" => %{"memory_gb" => 8}}} = change.(%{host_id: second_id}) |> json_response(200)
    end

    # A Mac's VMs from the page to the machine and back, over the HTTP both sides speak. The agent is these reports,
    # which the Go agent's own tests emit as the contract has them; that agent's side of each step is tested there.
    test "a Mac's ticket VM takes the size a person set and is deleted; its first VM is deleted and stays gone past a restart of either side" do
      :ok = put_ticket_record("01MA098SYBNEAD3PP5SMV4CQD6", "default")
      %{"token" => token} = mint(%{owner_id: "pac_owned"}) |> json_response(200)
      %{"host_id" => mac, "agent_credential" => credential} = post_json("/agent/enrol", %{token: token, name: "example-mac", kind: "machine"}) |> json_response(200)
      ticket_vm = "mac_report.json" |> contract() |> Map.fetch!("macos_vms") |> hd() |> Map.merge(%{"name" => "symphony-ticket-default-01MA", "key" => "default-01MA098SYBNEAD3PP5SMV4CQD6"})
      report = "mac_report.json" |> contract() |> Map.drop(~w(usage_minutes vm_diagnostics)) |> Map.merge(%{"first_vm_deleted" => false, "macos_vms" => []})
      say = fn said -> post_json("/agent/report", Map.merge(report, said), credential) |> json_response(200) end
      host = fn id -> build_conn() |> get("/api/v1/infrastructure/hosts") |> json_response(200) |> Map.fetch!("hosts") |> Enum.find(&(&1["id"] == id)) end

      control = fn method, path, body ->
        build_conn()
        |> put_req_header("authorization", "Bearer " <> control_token())
        |> put_req_header("content-type", "application/json")
        |> Phoenix.ConnTest.dispatch(@endpoint, method, "/api/v1/control/infrastructure/hosts/" <> path, Jason.encode!(body))
        |> json_response(200)
      end

      # The template: what the agent would take, then what a person sets, in the answer to its next report.
      assert %{"ticket_vm" => %{"cpu" => 6, "memory_mb" => 8192}, "first_vm_deleted" => false} = say.(%{})
      control.(:put, mac <> "/ticket_vm", %{cpu: 4, memory_mb: 12_288})
      assert %{"ticket_vm" => %{"cpu" => 4, "memory_mb" => 12_288}} = say.(%{})

      # A ticket's VM appears, and goes when a person deletes it.
      made = Map.merge(ticket_vm, %{"cpu" => 4, "memory_mb" => 12_288})
      say.(%{"macos_vms" => [made]})
      assert %{"macos_vms" => [%{"cpu" => 4, "repository" => "default", "delete" => %{"digest" => digest}}], "macos_image" => %{"copy" => %{"failed" => "the disk is full"}}} = host.(mac)

      {:ok, _event} =
        TicketEvents.record("default", "01MA098SYBNEAD3PP5SMV4CQD6", "run.dispatched", %{run_id: "01MA098SYBNEAD3PP5SMV4CQD6-1-1", host_id: mac, kind: "implementation"},
          run_id: "01MA098SYBNEAD3PP5SMV4CQD6-1-1"
        )

      # What the Mac and its job VM used, a minute after a minute: a person sees who took the processor.
      this_minute = DateTime.utc_now(:second) |> Map.put(:second, 0)

      minutes = fn ago ->
        for minute <- contract("mac_report.json")["usage_minutes"], do: Map.merge(minute, %{"minute" => this_minute |> DateTime.add(-ago, :minute) |> DateTime.to_iso8601(), "seconds_ago" => ago * 60})
      end

      for ago <- 6..2//-1, do: say.(%{"macos_vms" => [made, %{made | "name" => "symphony-job-greet", "kind" => "job", "key" => "greet"}], "usage_minutes" => minutes.(ago)})

      assert %{"usage" => [%{"vm" => nil, "cores" => 12}, %{"vm" => "symphony-job-greet", "cpu" => %{"highest" => 6.5}}], "usage_warnings" => warnings} = host.(mac)
      assert [%{"vm" => "symphony-job-greet", "process" => "mds_stores"}] = Enum.filter(warnings, &(&1["warning"] == "other_busy"))

      used = fn query, status -> build_conn() |> get("/api/v1/infrastructure/hosts/#{mac}/usage" <> query) |> json_response(status) end
      assert %{"kind" => "job", "point_minutes" => 1, "points" => points, "warnings" => [%{"until" => nil}, %{"until" => nil}]} = used.("?vm=symphony-job-greet&hours=1", 200)
      assert [%{"work_ids" => ["rnr_1"], "work" => %{"cpu_cores" => %{"average" => 3.5}}, "other_most" => [%{"name" => "mds_stores"}]} | _four] = points
      assert length(points) == 5
      assert [%{"id" => "rnr_1", "kind" => "github_job", "readings" => 1, "memory_mb" => %{"highest" => 2900}}] = hd(points)["work_items"]
      assert %{"work_summary" => %{"github_jobs" => %{"count" => 1, "peak_memory_mb" => %{"percentile_95" => 2900}}, "at_once" => at_once}} = used.("?vm=symphony-job-greet&hours=1", 200)
      assert [%{"runs" => 0, "github_jobs" => 1, "minutes" => 5, "cpu_cores" => %{"highest" => 6.5}}] = at_once
      assert %{"vm" => nil, "hours" => 24, "vms" => [%{"name" => "symphony-job-greet"}]} = used.("", 200)
      for query <- ["?hours=0", "?hours=721", "?hours=day", "?vm=../etc"], do: assert(%{"error" => _refused} = used.(query, 422))

      # An answer that was lost: the same diagnostics again.
      diagnostics = contract("mac_report.json")["vm_diagnostics"]
      for _twice <- 1..2, do: say.(%{"macos_vms" => [made], "vm_diagnostics" => diagnostics})
      assert [%{payload: %{names: ["mds_stores" <> _job]}}] = Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.vm_diagnostics_kept"))

      control.(:delete, mac <> "/macos_vms/" <> made["name"], %{by: "Tony", confirmed: digest})
      assert {:ok, [%{type: "run.stop"}, %{type: "run.remove"}]} = CommandStream.connect(mac, nil)
      assert %{"macos_vms" => [%{"deleting" => %{"by" => "Tony"}}]} = host.(mac)
      say.(%{})
      assert %{"macos_vms" => []} = host.(mac)

      # The first VM: made, off by a person, deleted by them.
      %{"host_id" => first} = post_json("/agent/host_vm/enrolment", %{platform: "macos", making: "create"}, credential) |> json_response(200)
      off = %{"host_id" => first, "name" => "symphony-host", "state" => "Off", "stopped" => true}
      say.(%{"host_vms" => [off]})
      assert %{"delete" => %{"title" => "Delete symphony-host on example-mac?", "refused" => nil, "digest" => digest}} = host.(first)
      control.(:delete, first, %{by: "Tony", confirmed: digest})

      # Symphony restarts before the Mac heard: what was asked is in its store, and is asked again.
      :ok = CommandStream.withdraw(mac, "vm.delete", first)
      restart_store()
      {:ok, _pending} = Control.connect(mac, nil)
      assert_receive {CommandStream, :command, %{type: "vm.delete", host_id: ^first, step_id: step_id}}
      assert %{"host_vms" => [%{"host_id" => ^first, "deleting" => true}]} = say.(%{"host_vms" => [Map.put(off, "deleting", true)]})
      assert %{"status" => "Deleting VM"} = host.(first)

      gone = %{"host_id" => first, "name" => "symphony-host", "state" => "Deleted", "deleted" => true, "last_command" => %{"type" => "vm.delete", "ok" => true, "step_id" => step_id}}
      say.(%{"host_vms" => [gone], "first_vm_deleted" => true})
      assert Enum.any?(1..300, fn _ -> host.(first) == nil || (Process.sleep(10) && false) end)

      # No restart of Symphony, no agent that lost what it kept and none from before deletions brings it back.
      restart_store()
      assert %{"first_vm_deleted_at" => "20" <> _at, "status" => nil} = host.(mac)
      assert %{"first_vm_deleted" => true, "host_vms" => [], "host_vm" => nil, "vm_settings" => nil} = say.(%{})
      say.(%{"host_vm" => %{"state" => "Missing"}, "host_vms" => nil, "deletes_vms" => nil, "first_vm_deleted" => nil, "macos_vms" => nil})

      for asked <- [%{}, %{making: "create"}, %{making: "create", name: "symphony-host"}] do
        assert %{"error" => %{"code" => "keep_host_vm", "message" => message}} = post_json("/agent/host_vm/enrolment", asked, credential) |> json_response(409)
        assert message == "The first VM of example-mac was deleted, and is not made again: add a VM instead."
      end

      assert host.(first) == nil
    end

    # Symphony starts again on what it stored.
    defp restart_store do
      case Supervisor.terminate_child(SymphonyElixir.Supervisor, RunStore) do
        :ok ->
          {:ok, _pid} = Supervisor.restart_child(SymphonyElixir.Supervisor, RunStore)

        {:error, :not_found} ->
          if pid = Process.whereis(RunStore), do: GenServer.stop(pid)
          {:ok, _pid} = GenServer.start(RunStore, [], name: RunStore)
      end
    end

    test "only a machine has a host VM", %{} do
      %{"agent_credential" => credential} = enrolled!()
      assert %{"error" => %{"code" => "not_a_machine"}} = post_json("/agent/host_vm/enrolment", %{}, credential) |> json_response(422)
    end
  end

  test "the PowerShell installer is gone: a machine joins from /join" do
    assert build_conn() |> get("/agent/install/windows") |> response(404)
  end

  describe "the binary" do
    @describetag :tmp_dir

    test "is served to anyone for a built architecture, and refused for others", %{tmp_dir: tmp_dir} do
      previous = Application.get_env(:symphony_elixir, :host_agent)
      on_exit(fn -> Application.put_env(:symphony_elixir, :host_agent, previous) end)
      Application.put_env(:symphony_elixir, :host_agent, url: "https://symphony.test/agent", binary_dir: tmp_dir)
      File.write!(Path.join(tmp_dir, "symphony-agent-linux-amd64"), "ELF-marker")

      conn = build_conn() |> get("/agent/binary/amd64")
      assert response(conn, 200) == "ELF-marker"
      assert ["application/octet-stream" <> _rest] = Plug.Conn.get_resp_header(conn, "content-type")

      assert %{"error" => %{"code" => "unknown_arch"}} = build_conn() |> get("/agent/binary/mips") |> json_response(404)
      assert %{"error" => %{"code" => "not_built"}} = build_conn() |> get("/agent/binary/arm64") |> json_response(404)
    end

    test "its SHA-256 is served to anyone, for the installer to tell an outdated agent", %{tmp_dir: tmp_dir} do
      previous = Application.get_env(:symphony_elixir, :host_agent)
      on_exit(fn -> Application.put_env(:symphony_elixir, :host_agent, previous) end)
      Application.put_env(:symphony_elixir, :host_agent, url: "https://symphony.test/agent", binary_dir: tmp_dir)
      File.write!(Path.join(tmp_dir, "symphony-agent-windows-amd64.exe"), "MZ agent")

      conn = build_conn() |> get("/agent/binary/windows-amd64/sha256")
      assert response(conn, 200) == Base.encode16(:crypto.hash(:sha256, "MZ agent"), case: :lower)
      assert %{"error" => %{"code" => "not_built"}} = build_conn() |> get("/agent/binary/arm64/sha256") |> json_response(404)
    end
  end

  test "a report of memory enough again starts the runs that waited for it, at once and once" do
    %{"agent_credential" => credential, "host_id" => host_id} = enrolled!()
    report = contract("report.json")
    reported = fn available -> post_json("/agent/report", put_in(report, ["capacity", "memory_available_mb"], available), credential) |> json_response(200) end
    reported.(1000)
    {:ok, _host} = Infrastructure.change_host_limits(host_id, %{"tickets" => 1})
    told_of_the_queue!()
    reported.(1200)
    refute_received :queue_changed
    reported.(6000)
    assert_received :queue_changed
    reported.(6100)
    refute_received :queue_changed
  end

  describe "the runner" do
    @describetag :tmp_dir

    test "is served to an enrolled host of either kind for this build's tree, and refused for others", %{tmp_dir: tmp_dir} do
      %{"agent_credential" => credential} = enrolled!()
      tree = String.duplicate("e", 40)
      previous = {Application.get_env(:symphony_elixir, :host_agent), Application.fetch_env(:symphony_elixir, :build)}

      on_exit(fn ->
        {host_agent, build} = previous
        Application.put_env(:symphony_elixir, :host_agent, host_agent)
        restore_build(build)
      end)

      Application.put_env(:symphony_elixir, :host_agent, url: "https://symphony.test/agent", runner_dir: tmp_dir)
      Application.put_env(:symphony_elixir, :build, runner_tree: tree)

      for platform <- ~w(darwin-arm64 linux-amd64 linux-arm64) do
        File.write!(Path.join(tmp_dir, "symphony-runner-#{tree}-#{platform}.tar.gz"), "tarball-marker-#{platform}")

        conn = agent_get("/agent/runner/#{tree}/#{platform}", credential)
        assert response(conn, 200) == "tarball-marker-#{platform}"
        assert ["application/gzip" <> _rest] = Plug.Conn.get_resp_header(conn, "content-type")
      end

      assert %{"error" => %{"code" => "unknown_tree"}} = agent_get("/agent/runner/#{String.duplicate("f", 40)}/darwin-arm64", credential) |> json_response(404)
      assert %{"error" => %{"code" => "unknown_platform"}} = agent_get("/agent/runner/#{tree}/amd64", credential) |> json_response(404)
      File.rm!(Path.join(tmp_dir, "symphony-runner-#{tree}-darwin-arm64.tar.gz"))
      assert %{"error" => %{"code" => "not_built"}} = agent_get("/agent/runner/#{tree}/darwin-arm64", credential) |> json_response(404)
    end
  end

  # Stands in for the orchestrator: the test is told each time it is asked to look at the queue again.
  defp told_of_the_queue! do
    test = self()

    start_supervised!(
      {Task,
       fn ->
         Process.register(self(), SymphonyElixir.Orchestrator)
         send(test, :listening)

         Enum.each(Stream.cycle([:ok]), fn _again ->
           receive do: ({:"$gen_call", from, :queue_changed} -> GenServer.reply(from, :ok) && send(test, :queue_changed))
         end)
       end}
    )

    assert_receive :listening
  end

  defp restore_build({:ok, build}), do: Application.put_env(:symphony_elixir, :build, build)
  defp restore_build(:error), do: Application.delete_env(:symphony_elixir, :build)
end
