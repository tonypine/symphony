defmodule SymphonyElixir.DeployWorld do
  @moduledoc """
  Everything a deploy reaches, as stand-ins a test can break: a repository with a `.symphony/manifest.yml`
  (`shop`: a site, an api that migrates, postgres and redis), Cloudflare's API and ghcr behind the drivers'
  `Req.Test` stub, the public address as someone outside gets it, and a host whose agent the test speaks for.
  Nothing real is reached and no credential is real.

  The public address answers as Cloudflare's edge would: from the DNS record, through the tunnel's ingress rules.
  """

  import ExUnit.Callbacks

  alias SymphonyElixir.{Infrastructure, SavedEnvironments, TestSupport}
  alias SymphonyElixir.Infrastructure.{CommandStream, Compose, Deploy, DeployRunner, Deploys, EnvironmentDraft}
  alias SymphonyElixir.Infrastructure.Drivers.Driver
  alias SymphonyElixir.Infrastructure.{Environment, Host, Registry, Store}

  @repository "shop"
  @hostname "shop.example.com"
  @password "registry-marker-token"
  @api "/client/v4"

  @manifest """
  version: 7
  status: mapped
  facts_hash: 0123456789abcdef
  parts: []
  toolchain: {lint: [{name: x, check: "true", cost: fast, tool: other, source: a b}]}
  deploy:
    services:
      site: {image: ghcr.io/acme/shop-site, port: 3000, needs: [api], env: {API_URL: "http://api:3001"}}
      api: {image: ghcr.io/acme/shop-api, port: 3001, needs: [postgres, redis]}
    public: site
    migrate: {service: api, command: [bin/migrate, up]}
  """

  def repository, do: @repository
  def hostname, do: @hostname

  @doc "The world with nothing deployed: the environment saved, its host enrolled and reporting. Call it in a `setup` after `set_req_test_to_shared`."
  def start(_context \\ %{}) do
    :ok = SymphonyElixir.RunStore.clear()
    root = Path.join(System.tmp_dir!(), "deploys-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    previous = Application.get_env(:symphony_elixir, :address)

    outside = start_supervised!({Agent, fn -> outside() end}, id: :outside)
    Req.Test.stub(Driver, &answer(&1, outside))

    reachability = [resolve: &resolve(&1, outside), req_options: [plug: &edge(&1, outside), connect_options: []]]
    Application.put_env(:symphony_elixir, :address, reachability: reachability)

    # The test moves each deploy on itself, at the moment it chooses: the app's own runner is held.
    runner = Process.whereis(DeployRunner)
    if runner, do: :sys.suspend(runner)

    on_exit(fn ->
      SymphonyElixir.RunStore.clear()
      if runner, do: :sys.resume(runner)
      TestSupport.restore_app_env(:address, previous)
      File.rm_rf(root)
    end)

    :ok = Infrastructure.put_image_pull_credential("puller", @password)
    {:ok, account} = Infrastructure.add_domain_provider_account("dpv_cloudflare", %{name: "main", credentials: %{api_token: "cf-marker-token"}})
    {host, credential} = enrolled!("pc")
    world = %{root: root, outside: outside, host: host, credential: credential, account: account}
    upstream = repository!(world)
    world = Map.put(world, :upstream, upstream)
    environment = save!(world)
    Map.merge(world, %{environment_id: environment.environment_id, revision: environment})
  end

  # The repository

  defp repository!(%{root: root}) do
    upstream = Path.join(root, "upstream")
    clone = Path.join(root, "clone")
    git!(root, ["init", "-q", "-b", "main", upstream])
    commit!(upstream, @manifest, "First version")
    git!(root, ["clone", "-q", upstream, clone])

    # Symphony's processes read its settings again by themselves, and end when they can't be.
    File.write!(Path.join(Path.dirname(SymphonyElixir.Workflow.symphony_file_path()), "WORKFLOW.md"), "---\n---\nShop.\n")

    File.write!(SymphonyElixir.Workflow.symphony_file_path(), """
    issues:
      provider: memory
    repositories:
      - key: #{@repository}
        route: {projects: [#{@repository}]}
        workspace: {repo: #{clone}}
    workspaces:
      root: #{Path.join(root, "workspaces")}
    execution:
      harnesses:
        codex:
          command: codex app-server
    runs:
      default: {harness: codex, provider: openai, model: gpt-test}
    """)

    upstream
  end

  @doc "Commits `manifest` to the repository's base branch and answers the commit's hash."
  def commit!(upstream, manifest \\ @manifest, message) do
    path = Path.join(upstream, ".symphony/manifest.yml")
    File.mkdir_p!(Path.dirname(path))
    if manifest, do: File.write!(path, manifest), else: File.rm!(path)
    git!(upstream, ["add", "-A"])
    git!(upstream, ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", message])
    git!(upstream, ["rev-parse", "HEAD"])
  end

  def manifest, do: @manifest

  @doc "The manifest with an api that needs file storage too."
  def file_storage_manifest, do: String.replace(@manifest, "needs: [postgres, redis]", "needs: [postgres, redis, file-storage]")

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    String.trim(output)
  end

  # The environment and its host

  @doc "Saves the environment with `attrs` over its usual ones, and answers the revision."
  def save!(world, attrs \\ %{}) do
    {:ok, %{revision: revision}} = world |> draft("production") |> Map.merge(attrs) |> EnvironmentDraft.save("tony")
    revision
  end

  @doc "Saves the environment's revision as `attrs` has it, without the checks a draft goes through."
  def save_unchecked!(world, attrs), do: SavedEnvironments.save!(@repository, "production", Map.merge(%{host_id: world.host.id, addresses: saved_address(world, "shop")}, attrs))

  @doc "A revision's addresses with the site at `<subdomain>.example.com`."
  def saved_address(world, subdomain), do: %{"site" => %{"name" => subdomain <> ".example.com", "domain_provider_account_id" => world.account.id}}

  @doc "The draft of the world's environment `name` as it is saved, or of a new one."
  def draft(world, name) do
    saved = Enum.find(Infrastructure.list_environments(@repository), &(&1.name == name))
    Map.merge(settings(world), %{repository_id: @repository, environment_id: saved && saved.id, name: name})
  end

  def settings(world) do
    %{
      host_id: world.host.id,
      services: %{"site" => %{"memory_mb" => 512}},
      addresses: %{"site" => address(world, "shop")}
    }
  end

  @doc "A draft's address `<subdomain>.example.com`."
  def address(world, subdomain), do: %{"subdomain" => subdomain, "domain" => "example.com", "account_id" => world.account.id}

  @doc "Another site on the world's host, `name` at `<name>.example.com`: the world with it for its environment."
  def another_site!(world, name) do
    {:ok, %{revision: revision}} = world |> draft(name) |> Map.put(:addresses, %{"site" => address(world, name)}) |> EnvironmentDraft.save("tony")
    %{world | environment_id: revision.environment_id, revision: revision}
  end

  @doc "A host enrolled as `name` whose agent carries deploys and has just reported."
  def host!(name), do: name |> enrolled!() |> elem(0)

  defp enrolled!(name) do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned", agent_url: "https://symphony.test/agent")
    attrs = %{name: name, agent_version: "0.2.0"}
    {:ok, %{host: host, agent_credential: credential}} = Infrastructure.enrol_host(token, attrs)
    {report!(host), credential}
  end

  @doc "The host's agent reports, with `attrs` over a healthy host's report."
  def report!(host, attrs \\ %{}) do
    report = %{
      "status" => "live",
      "services" => %{Compose.connector() => "healthy"},
      "machine" => %{"ram_gb" => 32, "vcpu" => 8},
      "agent_version" => "0.2.0",
      "agent_arch" => "amd64",
      "carries_deploys" => true,
      "carries_undo" => true,
      "carries_removals" => true,
      "file_storage" => %{"ready" => true, "room_gb" => 42},
      "contents" => %{"projects" => []}
    }

    {:ok, host} = Infrastructure.report_host(host.id, Map.merge(report, attrs))
    host
  end

  @doc "Makes `revision` what its environment was applied at, as one applied before deploys existed is, its passwords made."
  def applied_before_deploys!(revision) do
    {:ok, environment, []} =
      Store.write(fn -> with({:ok, environment} <- Store.update(Environment, revision.environment_id, %{applied_revision_id: revision.id}, DateTime.utc_now()), do: {:ok, environment, []}) end)

    names = for service <- Compose.rendered_services(), Map.has_key?(revision.services, service), do: "#{environment.repository_id}/#{environment.name}/#{String.upcase(service)}_PASSWORD"
    :ok = Infrastructure.generate_passwords(names)
    revision
  end

  # The public address, outside

  defp outside do
    %{
      tunnels: %{},
      records: %{},
      ingress: %{},
      next: 1,
      refuse: %{},
      lose: %{},
      late: [],
      calls: [],
      down: false,
      health: 200,
      images: %{},
      manifests: %{},
      registry_calls: [],
      runs: %{},
      jobs: %{},
      rerun: {"", 0},
      github_down: nil,
      github_calls: []
    }
  end

  @doc """
  Puts the world's repository on GitHub, as `acme/shop`: `runs` are the workflow runs it lists by commit, `jobs` those of a
  failed one by its id, `rerun` what `gh` prints and exits with when a run is run again, and `github_down` the same for every question, or `:exit`, which ends who asked.
  """
  def on_github!(world) do
    outside = world.outside
    previous = Application.get_env(:symphony_elixir, :version_builds)
    repositories = fn -> [%{key: @repository, github: "acme/shop"}] end
    gh_runner = fn args, _opts -> github(outside, args) end
    Application.put_env(:symphony_elixir, :version_builds, repositories: repositories, gh_runner: gh_runner)
    on_exit(fn -> TestSupport.restore_app_env(:version_builds, previous) end)
    world
  end

  defp github(outside, ["api", "repos/acme/shop/actions/" <> path | _method]) do
    state = Agent.get_and_update(outside, &{&1, Map.update!(&1, :github_calls, fn calls -> calls ++ [path] end)})

    cond do
      state.github_down == :exit ->
        exit(:boom)

      state.github_down ->
        state.github_down

      String.ends_with?(path, "/rerun-failed-jobs") ->
        state.rerun

      commit = Regex.run(~r/head_sha=(\w+)/, path, capture: :all_but_first) ->
        {Jason.encode!(%{"workflow_runs" => state.runs[hd(commit)] || []}), 0}

      true ->
        [_all, run_id] = Regex.run(~r{^runs/(\d+)/}, path)
        {Jason.encode!(%{"jobs" => state.jobs[run_id] || []}), 0}
    end
  end

  @doc "A workflow run as GitHub lists it, with `changes` over one of `ci` that passed."
  def workflow_run(changes \\ %{}) do
    Map.merge(
      %{
        "id" => 1,
        "name" => "ci",
        "event" => "push",
        "head_branch" => "main",
        "run_attempt" => 1,
        "status" => "completed",
        "conclusion" => "success",
        "html_url" => "https://github.com/acme/shop/actions/runs/1",
        "run_started_at" => "2026-12-25T18:41:00Z",
        "updated_at" => "2026-12-25T19:02:00Z"
      },
      changes
    )
  end

  @doc "A failed job as GitHub lists it."
  def failed_job(name, started_at, completed_at) do
    %{
      "id" => 7,
      "name" => name,
      "conclusion" => "failure",
      "html_url" => "https://github.com/acme/shop/actions/runs/1/job/#{name}",
      "started_at" => started_at,
      "completed_at" => completed_at,
      "steps" => []
    }
  end

  def outside(world), do: Agent.get(world.outside, & &1)
  def change(world, fun), do: Agent.update(world.outside, fun)

  @doc "Has Cloudflare refuse `method` on `path` (without its prefix) with `status`; nil has it answer again."
  def refuse(world, method, path, status), do: change(world, &put_in(&1, [:refuse, {method, path}], status))

  @doc """
  Has the next `method` on `path` get no answer, once: the write is `:applied`, `:never` is, or is `:late`, applied
  when the test says so (`land!/1`), after whatever came meanwhile. With an answer that says nothing of the write,
  `{answer, outcome}`, where `answer` is a status, `:unreadable`, or `:killed`, which ends who asked as Symphony's own
  end does.
  """
  def lose(world, method, path, outcome), do: change(world, &put_in(&1, [:lose, {method, path}], outcome))

  @doc "Applies the late writes Cloudflare still held."
  def land!(world) do
    change(world, fn state ->
      Enum.reduce(state.late, %{state | late: []}, fn {method, parts, query, body}, state -> state |> cloudflare(method, parts, query, body) |> elem(1) end)
    end)
  end

  @doc "The public records, by name, to what they point at."
  def records(world), do: for({_id, record} <- outside(world).records, into: %{}, do: {record["name"], record["content"]})

  defp resolve(name, outside) do
    for {id, %{"name" => ^name}} <- Agent.get(outside, & &1.records), do: ip(id)
  end

  # Each record has an address of its own, so a request says which name it asks for.
  defp ip("rec" <> number), do: "203.0.113.#{number}"

  # `down` is a site that does not answer through the tunnel.
  defp edge(conn, outside) do
    state = Agent.get(outside, & &1)
    record = Enum.find_value(state.records, fn {id, record} -> ip(id) == conn.host && record end)
    rules = state.ingress[String.replace_suffix(record["content"], ".cfargotunnel.com", "")] || []
    rule = Enum.find(rules, &(&1["hostname"] in [nil, record["name"]] and conn.request_path =~ Regex.compile!(&1["path"] || "")))

    status =
      case rule["service"] do
        "http_status:" <> status -> String.to_integer(status)
        _service when state.down -> 502
        _service -> state.health
      end

    Plug.Conn.send_resp(conn, status, "")
  end

  # ghcr and Cloudflare

  defp answer(%{host: "ghcr.io" = host} = conn, outside) do
    held(outside, host)
    registry(conn, Plug.Conn.get_req_header(conn, "authorization"), outside)
  end

  defp answer(conn, outside) do
    conn = Plug.Conn.fetch_query_params(conn)
    {:ok, raw, conn} = Plug.Conn.read_body(conn)
    body = if raw == "", do: nil, else: Jason.decode!(raw)
    path = String.replace_prefix(conn.request_path, @api, "")

    held(outside, path)

    call = {conn.method, String.split(path, "/", trim: true), conn.query_params, body}

    case Agent.get_and_update(outside, &taken(%{&1 | calls: &1.calls ++ [{conn.method, path}]}, {conn.method, path}, call)) do
      :lost -> Req.Test.transport_error(conn, :timeout)
      {:lost, :killed} -> exit(:killed)
      {:lost, :unreadable} -> Req.Test.json(conn, %{"success" => true})
      {:lost, status} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"success" => false})
      {status, result} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"success" => status < 300, "result" => result})
    end
  end

  # What Cloudflare answers `call`, `:lost` for no answer, and what it has after it.
  defp taken(state, key, {method, parts, query, body} = call) do
    {lost, lose} = Map.pop(state.lose, key)
    state = %{state | lose: lose}

    case {state.refuse[key], lost} do
      {status, _lost} when status != nil -> {{status, nil}, state}
      {nil, nil} -> cloudflare(state, method, parts, query, body)
      {nil, :applied} -> {:lost, state |> cloudflare(method, parts, query, body) |> elem(1)}
      {nil, :never} -> {:lost, state}
      {nil, :late} -> {:lost, %{state | late: state.late ++ [call]}}
      {nil, {answer, done}} -> state |> put_in([:lose, key], done) |> taken(key, call) |> put_elem(0, {:lost, answer})
    end
  end

  # The function under `before` is run once, before the answer of its path (ghcr.io's: any).
  defp held(outside, path) do
    hold = Agent.get_and_update(outside, fn state -> Map.pop(state, :before, {nil, nil}) end)

    case hold do
      {^path, hold} -> hold.()
      {nil, nil} -> :ok
      other -> Agent.update(outside, &Map.put(&1, :before, other))
    end
  end

  defp registry(%{request_path: "/token"} = conn, _authorization, _outside), do: Req.Test.json(conn, %{"token" => "bearer"})

  defp registry(conn, [], _outside) do
    challenge = ~s(Bearer realm="https://ghcr.io/token",service="ghcr.io",scope="repository:acme/shop:pull")
    conn |> Plug.Conn.put_resp_header("www-authenticate", challenge) |> Plug.Conn.send_resp(401, "{}")
  end

  defp registry(conn, _bearer, outside) do
    [_v2, _owner, image, "manifests", asked] = String.split(conn.request_path, "/", trim: true)
    Agent.update(outside, &Map.update!(&1, :registry_calls, fn calls -> calls ++ [{image, asked}] end))
    state = Agent.get(outside, & &1)

    # By image, or by image and tag.
    case {state.images[{image, asked}] || Map.get(state.images, image, 200), asked} do
      {200, "sha256:" <> _ = digest} ->
        body = state.manifests[digest]
        Plug.Conn.send_resp(conn, if(body, do: 200, else: 404), body || "{}")

      {200, commit} ->
        Plug.Conn.send_resp(conn, 200, published(outside, "#{image}-#{commit}"))

      {status, _asked} ->
        Plug.Conn.send_resp(conn, status, "{}")
    end
  end

  # The manifest of an image, which the registry then also has by its digest.
  defp published(outside, name) do
    body = Jason.encode!(%{"manifests" => [%{"digest" => name, "platform" => %{"os" => "linux", "architecture" => "amd64"}}]})
    Agent.update(outside, &put_in(&1, [:manifests, "sha256:" <> Base.encode16(:crypto.hash(:sha256, body), case: :lower)], body))
    body
  end

  @doc "The digest the registry stand-in gives `image` at `commit`."
  def digest(image, commit) do
    {:ok, digest} = Registry.digest("ghcr.io/acme/" <> image, commit, "linux-amd64", %{"username" => "puller", "token" => @password})
    "ghcr.io/acme/#{image}@#{digest}"
  end

  defp cloudflare(state, "GET", ["user", "tokens", "verify"], _query, _body), do: {{200, %{"status" => "active"}}, state}
  defp cloudflare(state, "GET", ["zones"], %{"name" => "example.com" = name}, _body), do: {{200, [%{"id" => "z1", "name" => name, "account" => %{"id" => "a1"}}]}, state}

  defp cloudflare(%{other_zone: name} = state, "GET", ["zones"], %{"name" => name}, _body),
    do: {{200, [%{"id" => "z2", "name" => name, "account" => %{"id" => "a2"}}]}, state}

  defp cloudflare(state, "GET", ["zones"], %{"name" => _other}, _body), do: {{200, []}, state}
  defp cloudflare(state, "GET", ["zones"], _query, _body), do: {{200, [%{"id" => "z1", "name" => "example.com", "account" => %{"id" => "a1"}}]}, state}

  # The driver's question whether the token may write: an empty body is refused as invalid.
  defp cloudflare(state, "POST", _path, _query, body) when body in [nil, %{}], do: {{400, nil}, state}

  defp cloudflare(state, "GET", ["accounts", "a1", "cfd_tunnel"], %{"name" => name}, _body),
    do: {{200, for({id, ^name} <- state.tunnels, do: %{"id" => id, "name" => name})}, state}

  defp cloudflare(state, "POST", ["accounts", "a1", "cfd_tunnel"], _query, %{"name" => name}) do
    id = "tun#{state.next}"
    {{200, %{"id" => id}}, %{state | tunnels: Map.put(state.tunnels, id, name), next: state.next + 1}}
  end

  defp cloudflare(state, "DELETE", ["accounts", "a1", "cfd_tunnel", _id, "connections"], _query, _body), do: {{200, %{}}, state}
  defp cloudflare(state, "DELETE", ["accounts", "a1", "cfd_tunnel", id], _query, _body), do: {{200, %{}}, %{state | tunnels: Map.delete(state.tunnels, id)}}

  defp cloudflare(state, "GET", ["accounts", "a1", "cfd_tunnel", id, "token"], _query, _body), do: {{200, "token-of-" <> id}, state}

  defp cloudflare(state, "GET", ["accounts", "a1", "cfd_tunnel", id, "configurations"], _query, _body),
    do: {{200, %{"config" => Map.put(state[:settings] || %{}, "ingress", state.ingress[id])}}, state}

  defp cloudflare(state, "PUT", ["accounts", "a1", "cfd_tunnel", id, "configurations"], _query, body),
    do: {{200, %{}}, state |> put_in([:ingress, id], body["config"]["ingress"]) |> Map.put(:settings, Map.delete(body["config"], "ingress"))}

  defp cloudflare(state, "GET", ["zones", "z2", "dns_records"], _query, _body), do: {{200, []}, state}

  defp cloudflare(state, "GET", ["zones", "z1", "dns_records"], %{"name" => name}, _body),
    do: {{200, for({id, %{"name" => ^name} = record} <- state.records, do: Map.put(record, "id", id))}, state}

  defp cloudflare(state, "POST", ["zones", "z1", "dns_records"], _query, body) do
    id = "rec#{state.next}"
    {{200, %{"id" => id}}, %{state | records: Map.put(state.records, id, body), next: state.next + 1}}
  end

  defp cloudflare(state, method, ["zones", "z1", "dns_records", id], _query, body) do
    case {method, Map.fetch(state.records, id)} do
      {"GET", {:ok, record}} -> {{200, record}, state}
      {"PATCH", {:ok, record}} -> {{200, %{"id" => id}}, %{state | records: Map.put(state.records, id, Map.merge(record, body))}}
      {"DELETE", {:ok, _record}} -> {{200, %{}}, %{state | records: Map.delete(state.records, id)}}
      {_method, :error} -> {{404, nil}, state}
    end
  end

  # A deploy's way

  def deploy(id), do: Store.read(fn -> Store.get(Deploy, id) end)
  def environment(world), do: Store.read(fn -> Store.get(Environment, world.environment_id) end)
  def host(world), do: Store.read(fn -> Store.get(Host, world.host.id) end)

  def start!(world, commit \\ nil) do
    {:ok, deploy} = Deploys.start(world.environment_id, %{commit: commit, by: "tony"})
    deploy
  end

  @doc "Moves the deploy on until it waits or ends, at `now`, an agent at the address step having just read its services again."
  def advance(deploy, now \\ DateTime.utc_now()) do
    with %{stage: "address", host_id: host_id} <- deploy(deploy.id), do: heard!(host_id, now)

    case Deploys.advance(deploy.id, now) do
      :again -> advance(deploy, now)
      :wait -> if(deploy(deploy.id).stage == "stop" and not applied?(deploy(deploy.id).host_id), do: applied!(deploy, now), else: :wait)
      moved -> moved
    end
  end

  # A host that has just been told runs what it is to run, and stopped the rest, unless a test says what it has.
  defp applied!(deploy, now) do
    stopped!(deploy(deploy.id).host_id)
    advance(deploy, now)
  end

  defp applied?(host_id) do
    {:ok, manifest} = Infrastructure.manifest_for_host(host_id)
    Store.read(fn -> Store.get(Host, host_id) end).last_report["host_manifest_id"] == manifest.id
  end

  @doc "The host applied its newest manifest, and has `stopping` still to stop."
  def stopped!(host_id, stopping \\ []) do
    {:ok, manifest} = Infrastructure.manifest_for_host(host_id)

    {:ok, _host, []} =
      Store.write(fn ->
        host = Store.get(Host, host_id)
        {:ok, host} = Store.update(Host, host_id, %{last_report: Map.merge(host.last_report, %{"host_manifest_id" => manifest.id, "stopping" => stopping})}, DateTime.utc_now())
        {:ok, host, []}
      end)

    :ok
  end

  @doc "The host's agent read its services at `now`."
  def heard!(host_id, now) do
    at = DateTime.to_iso8601(now)

    {:ok, _host, []} =
      Store.write(fn ->
        host = Store.get(Host, host_id)
        {:ok, host} = Store.update(Host, host_id, %{last_reported_at: at, last_report: Map.put(host.last_report, "services_read_at", at)}, now)
        {:ok, host, []}
      end)
  end

  @doc "What the agent says of the deploy: `state`, with its steps done, and `attrs` over that."
  def said(deploy, state, attrs \\ %{}) do
    at = DateTime.to_iso8601(DateTime.utc_now())
    steps = for name <- ~w(pull data migrate start), do: %{"name" => name, "state" => "done", "started_at" => at, "seconds" => 2}
    Map.merge(%{"id" => deploy.id, "state" => state, "steps" => steps, "migration_output" => "1 migration"}, attrs)
  end

  @doc "Takes a started deploy to live, as its host and the address answering it would."
  def finish!(world, deploy) do
    :wait = advance(deploy)
    report!(world.host, %{"deploys" => [said(deploy, "started")]})
    # Each address answers three times.
    true = Enum.any?(1..12, fn _answer -> advance(deploy) == :ended or deploy(deploy.id).state != "running" end)
    %{state: "live"} = deploy(deploy.id)
  end

  @doc "Makes the calling process the host's command stream."
  def listen(host) do
    {:ok, waiting} = CommandStream.connect(host.id, nil)
    on_exit(fn -> for type <- ~w(environments.changed host.read_projects host.read_passwords), do: CommandStream.withdraw(host.id, type) end)
    waiting
  end
end
