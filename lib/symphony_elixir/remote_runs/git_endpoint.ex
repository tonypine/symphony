defmodule SymphonyElixir.RemoteRuns.GitEndpoint do
  @moduledoc """
  Symphony's smart-HTTP git server for remote runs (`/run-api/:run_id/git/*`,
  `SymphonyElixirWeb.RunGitController`): a runner in a sandbox holds no GitHub credential, so it
  clones from and pushes to Symphony, which serves its own clone of the run's repository
  (`SymphonyElixir.RemoteRuns.RepoClone`: the managed clone of `workspace.source`, or the checkout
  `workspace.repo` names) with `git http-backend`. The runner authenticates as on the rest
  of the Run API, with its run token in `Authorization: Bearer` (`SymphonyElixirWeb.Plugs.RunCredential`);
  a git client sends it with `git -c http.extraHeader="Authorization: Bearer <token>" clone <url>`.

  The sandbox runs untrusted code, so only the smart protocol's three requests are served: the ref
  advertisement (`GET info/refs?service=git-upload-pack|git-receive-pack`), a fetch
  (`POST git-upload-pack`) and a push (`POST git-receive-pack`). A request body is spooled to a
  temporary file as it arrives, up to a limit per service, and `git http-backend` reads it from
  there; its answer to a fetch is streamed back as it is written.

  A push is guarded before git sees it: the receive-pack commands at the head of the body are parsed
  and `check_push/2` must allow every one, so a run updates `refs/heads/<its spec's branch>` and
  nothing else, and never deletes it. A refusal is answered as git's own report, `ng <ref> <reason>`
  and an `error:` line on the side band, so the client prints the reason. The objects of a push are
  only in its pack, so whether it is a fast-forward is checked by `git receive-pack` itself, run with
  `receive.denyNonFastForwards` and `receive.denyDeletes` (and `receive.fsckObjects`), and a first
  push (an old id of zeros) fails there when the branch exists. Hooks are off.

  Once git has moved the branch, Symphony pushes it to the clone's origin
  (`SymphonyElixir.RemoteRuns.RepoClone.origin_url/1`) with its own credentials through the
  guards of `github_push_branch` (`SymphonyElixir.AgentTools.GitHub.push_branch_to_origin/4`: origin
  and push URLs, protected paths but those the ticket's decisions unlocked, secret patterns in the
  added lines, a changed `.symphony/manifest.yml` that Symphony's loader takes, the repo's push check) and records `git.pushed` on the ticket. When a guard refuses
  or the push fails, the branch is moved back in the clone, `git.push_failed` is recorded, and the
  client is told its push was refused and why: nothing reports a push that did not reach GitHub.
  Each outcome logs one `remote_runs.git_push` line.

  A `git http-backend` that answers 5xx, exits with an error or ends before its answer logs one
  `git http-backend failed` line with the run, the ticket and what git printed on its standard error
  (with no credential of a URL): the client is only told the status.

  The push check (`push_check` in the repo's WORKFLOW.md) is proved from what Symphony recorded,
  never from a file in the clone: the run's `fast_checks` step, and its `types` step when the spec
  has one, passed (`step.completed`) at the head being pushed.

  Each answer stays within Cloudflare's limits (`SymphonyElixir.RemoteRuns.TransferLimits`): a
  fetch sends git's own keep-alive every 5 s (`uploadpack.keepAlive`); a push to a client reading a
  side band (every git asks for one) answers at once and sends an empty side-band packet every
  `TransferLimits.keep_alive_ms/0` while git takes the pack and GitHub takes the branch, then git's
  report or the refusal. A push larger than one request comes in parts
  (`SymphonyElixir.Runner.Git.push_branch/4`), each to a part ref (`part_ref/2`) a run may only
  create, at its own commit; only the branch goes on to GitHub, and once it has, the parts are
  deleted. The parts of a run that failed or ended before are deleted at its end and when the next
  run on the branch starts (`drop_parts/2`).

  A runner's fetch first brings the clone's branch up to GitHub's (`catch_up/4`), and its base branch, so
  either that moved on GitHub while the run works reaches the run. A push holds the branch's lock
  (`RepoClone.with_branch_lock/3`) from git moving it to GitHub taking it or the move undone, so a
  catch-up never resets a branch GitHub has not taken yet. A run sees only its own branch and the base branch, in the clone and as `origin`'s
  (`transfer.hideRefs`): never another ticket's branch. Fetches are served at protocol v0 or v1
  only, where a client may ask only for what was advertised.

  The run is read from its spec (`SymphonyElixir.RunStore.get_run_spec/1`, the map
  `SymphonyElixir.RemoteRuns.RunSpec.encode/1` returns), kept when the run was dispatched.
  """

  import Plug.Conn

  require Logger

  alias Plug.Conn
  alias SymphonyElixir.AgentTools.{AddedSecrets, GitHub}
  alias SymphonyElixir.{Config, PathUnlock, RunStore, TicketEvents, Workspace}
  alias SymphonyElixir.RemoteRuns.{RepoClone, TransferLimits}

  @services ~w(git-upload-pack git-receive-pack)
  # The most a request body may hold: a fetch's wants and haves, and a push's commands and pack.
  @request_limits %{"git-upload-pack" => 32 * 1024 * 1024, "git-receive-pack" => 2 * 1024 * 1024 * 1024}
  @read_bytes 1_048_576
  # The most of a push's body read for its commands.
  @commands_bytes 65_536
  # Side-band packets carry at most 1000 bytes (`side-band`); a report is cut to fit.
  @band_bytes 990
  @flush "0000"
  @command ~r/\A([0-9a-f]{40}|[0-9a-f]{64}) ([0-9a-f]{40}|[0-9a-f]{64}) (\S+)\z/
  # Protocol v2 lets a fetch ask for any object by id, past `transfer.hideRefs`; v0 and v1 only.
  @protocol ~r/\Aversion=[01]\z/
  @check_steps ["fast_checks", "types"]
  @parts "refs/symphony/parts/"
  # An empty packet on side band 1: git's own keep-alive (`receive.keepAlive`).
  @keep_alive "0005\x01"
  @error_max 2_000
  @github_words_max 400
  # The most of git's standard error one log line holds.
  @stderr_words_max 2_000
  @backend_config [
    {"http.uploadpack", "true"},
    {"http.receivepack", "true"},
    # A fetch sends something at least every 5 s while git prepares its pack, well under
    # Cloudflare's 100 s (`TransferLimits`).
    {"uploadpack.keepAlive", "5"},
    {"core.hooksPath", "/dev/null"},
    {"receive.denyDeletes", "true"},
    {"receive.denyNonFastForwards", "true"},
    {"receive.fsckObjects", "true"}
  ]

  @type ref_update :: {old :: String.t(), new :: String.t(), ref :: String.t()}

  @doc """
  Serves `path` (the segments after `git/`) of run `run_id`'s repository: a ref advertisement, a
  fetch or a guarded push (see the moduledoc). `404` for a run with no spec, a repository Symphony
  keeps no clone of, or any other path.
  """
  @spec serve(Conn.t(), String.t(), [String.t()]) :: Conn.t()
  def serve(%Conn{} = conn, run_id, path) when is_binary(run_id) and is_list(path) do
    conn = fetch_query_params(conn)

    with {:ok, run} <- run(conn, run_id),
         {:ok, request} <- request(conn, path) do
      serve_request(conn, run, request)
    else
      {:error, conn, status, message} -> send_resp(conn, status, message)
    end
  end

  @doc """
  Whether a run with `run_spec` may make `ref_updates`, the `{old, new, ref}` commands of a push:
  every one must update `refs/heads/<run_spec.repo.branch>`, and none may delete it. Whether an
  update is a fast-forward is git's to check (see the moduledoc). A part of a push (`part_ref/2`) may
  be created, at its own commit, and never moved.
  """
  @spec check_push(map(), [ref_update()]) :: :ok | {:refused, String.t()}
  def check_push(%{repo: %{branch: branch}}, ref_updates) when is_list(ref_updates) do
    allowed = "refs/heads/" <> branch

    Enum.find_value(ref_updates, :ok, fn
      {old, new, ref} -> if not part?(branch, {old, new, ref}), do: branch_update(allowed, ref, new)
    end)
  end

  defp branch_update(allowed, ref, _new) when ref != allowed, do: {:refused, "this run may push only #{allowed}, not #{ref}"}
  defp branch_update(allowed, _ref, new), do: if(zero_id?(new), do: {:refused, "this run may not delete #{allowed}"})

  @doc """
  The ref a part of a push larger than one request goes to (`SymphonyElixir.Runner.Git.push_branch/4`):
  `refs/symphony/parts/<branch, hex>/<commit>`. The branch is hex so that one branch's parts are never
  under another's (`a`'s would hold `a/b`'s). Only Symphony's clone holds it, never GitHub; a run may
  only make one (each names its own commit), and they are deleted once the branch reaches GitHub.
  """
  @spec part_ref(String.t(), String.t()) :: String.t()
  def part_ref(branch, commit), do: parts(branch) <> commit

  defp parts(branch), do: @parts <> Base.encode16(branch, case: :lower) <> "/"

  @doc "Deletes every part of a push to `branch` (`part_ref/2`) from the clone `clone`."
  @spec drop_parts(Path.t(), String.t()) :: :ok
  def drop_parts(clone, branch) do
    {output, _status} = Workspace.safe_git(["for-each-ref", "--format=%(refname)", parts(branch)], cd: clone, stderr_to_stdout: true)
    for ref <- String.split(output, "\n", trim: true), do: Workspace.safe_git(["update-ref", "-d", ref], cd: clone, stderr_to_stdout: true)
    :ok
  end

  defp part?(branch, {old, new, ref}), do: zero_id?(old) and ref == part_ref(branch, new)

  defp run(conn, run_id) do
    with {:spec, %{ticket: %{repo_key: repo_key}} = spec} <- {:spec, RunStore.get_run_spec(run_id)},
         {:ok, clone} <- RepoClone.path(repo_key, clone_if_missing: true),
         {:ok, origin_url} <- RepoClone.origin_url(repo_key) do
      base_branch = Config.base_branch(repo_key)
      {:ok, %{run_id: run_id, spec: spec, clone: clone, origin_url: origin_url, base_branch: base_branch}}
    else
      {:spec, _none} -> {:error, conn, 404, "No such run"}
      _other -> {:error, conn, 404, "The run's repository is not served"}
    end
  end

  @doc """
  Brings `clone`'s `branch` of `ticket`'s run (`issue_id`, `repo_key`, `identifier`) to GitHub's head
  (`RepoClone.catch_up_branch/3`), with the ticket's refused heads (`refused_heads/2`): before a
  ticket's run starts (`SymphonyElixir.RemoteRuns.Dispatcher`) and at each fetch of its runner. A
  branch it kept, or moved past commits GitHub lacks, is logged and recorded on the ticket as a
  note naming the branch, both heads and those commits, once per run and outcome, so a person can
  settle a branch that stays. Neither fails the caller.
  """
  @spec catch_up(Path.t(), map(), String.t(), String.t() | nil) :: RepoClone.catch_up()
  def catch_up(clone, %{repo_key: repo_key, issue_id: issue_id} = ticket, branch, run_id) when is_binary(branch) do
    refused = refused_heads(issue_id, branch)
    result = RepoClone.catch_up_branch(clone, branch, repo_key: repo_key, refused_heads: refused)
    record_catch_up(ticket, branch, run_id, result)
    result
  end

  @doc """
  The heads of the pushes of `branch` GitHub refused on ticket `issue_id`: the `head` of each of its
  `git.push_failed` events for that branch, oldest first. Commits only such a push carried are a
  run's, never a person's.
  """
  @spec refused_heads(String.t(), String.t()) :: [String.t()]
  def refused_heads(issue_id, branch) when is_binary(issue_id) and is_binary(branch) do
    events = with {:error, _reason} <- TicketEvents.query(issue_id, types: ["git.push_failed"], limit: :all), do: []
    Enum.uniq(for %{payload: %{branch: ^branch, head: head}} <- events, do: head)
  end

  defp record_catch_up(_ticket, _branch, _run_id, :ok), do: :ok

  defp record_catch_up(ticket, branch, run_id, result) do
    {key, text} = catch_up_words(branch, result)
    opts = [idempotency: "branch_catch_up:#{run_id}:#{branch}:#{key}"] ++ if(run_id, do: [run_id: run_id], else: [])
    recorded = TicketEvents.record(ticket.repo_key, ticket.issue_id, "note", %{text: String.slice(text, 0, 4_000)}, opts)

    Logger.warning(
      "remote_runs.ticket_branch_catch_up issue_id=#{ticket.issue_id} issue_identifier=#{Map.get(ticket, :identifier)} repo_key=#{ticket.repo_key} " <>
        "run_id=#{run_id} branch=#{branch} outcome=#{key} recorded=#{match?({:ok, _event}, recorded)}"
    )
  end

  defp catch_up_words(branch, {:moved, from, to, dropped}) do
    {"moved:#{from}:#{to}",
     "Symphony moved its copy of #{branch} from #{from} to GitHub's head #{to}, past commits GitHub never took " <>
       "(#{commits(dropped)}): they came from pushes GitHub refused, or the copy is Symphony's own clone. " <>
       "The commits stay in the clone, and GitHub's branch is unchanged."}
  end

  defp catch_up_words(branch, {:kept, {:apart, %{from: from, to: to, commits: lacked}}}) do
    {"apart:#{from}:#{to}",
     "Symphony kept its copy of #{branch} at #{from}, apart from GitHub's head #{to}: it holds commits GitHub lacks " <>
       "(#{commits(lacked)}) that no push GitHub refused names, so they may be a person's. The run does not get GitHub's " <>
       "head, and its push is refused until the branch in that checkout holds it (merge GitHub's head into it, or reset it to GitHub's)."}
  end

  defp catch_up_words(branch, {:kept, {:checked_out, worktrees}}) do
    {"checked_out",
     "Symphony kept its copy of #{branch}: a person's worktree has it checked out (#{Enum.join(worktrees, ", ")}), " <>
       "so the run may not get GitHub's head."}
  end

  defp catch_up_words(branch, {:kept, {:fetch_failed, error}}) do
    {"fetch_failed", "Symphony could not fetch GitHub's #{branch}, so its copy stays where it was and the run may not get GitHub's head: #{error}"}
  end

  defp commits(shas), do: Enum.map_join(shas, ", ", &String.slice(&1, 0, 12))

  defp request(%Conn{method: "GET", query_params: %{"service" => service}}, ["info", "refs"]) when service in @services,
    do: {:ok, %{service: service, method: "GET", path_info: "/info/refs", query: "service=" <> service}}

  defp request(%Conn{method: "POST"}, [service]) when service in @services,
    do: {:ok, %{service: service, method: "POST", path_info: "/" <> service, query: ""}}

  defp request(conn, _path), do: {:error, conn, 404, "Not found"}

  # A runner that fetches is told the branch as GitHub holds it now: it takes the branch in before its
  # push, which GitHub would refuse otherwise, and the base branch, which its pull request would conflict
  # with. The base a push's delivery fetched (`BasePush`) may be one GitHub has moved past since. A QA
  # run's branch is Symphony's own, at the head it verifies.
  defp serve_request(conn, run, %{method: "GET"} = request) do
    if request.service == "git-upload-pack" and to_string(Map.get(run.spec, :kind)) != "qa" do
      catch_up(run.clone, run.spec.ticket, run.spec.repo.branch, run.run_id)
      fetch_base(run)
    end

    run_backend(conn, run, Map.merge(request, %{stdin: "/dev/null", size: 0}), &stream_response/2)
  end

  defp serve_request(conn, run, %{service: service} = request) do
    spool = Path.join(System.tmp_dir!(), "symphony-run-git-#{System.unique_integer([:positive])}")

    try do
      with :ok <- content_type(conn, service),
           {:ok, conn, size} <- spool_body(conn, spool, @request_limits[service]) do
        answer(conn, run, Map.merge(request, %{stdin: spool, size: size}))
      else
        {:error, conn, status, message} -> send_resp(conn, status, message)
      end
    after
      File.rm(spool)
    end
  end

  # A base GitHub does not give now stays as the clone last fetched it; GitHub out of reach is on the ticket
  # already (`catch_up/4`).
  defp fetch_base(run) do
    with {:error, %{error: error, fetched_at: fetched_at}} <- RepoClone.fetch_newest(run.clone, run.base_branch) do
      ticket = run.spec.ticket

      Logger.warning(
        "remote_runs.base_not_fetched issue_id=#{ticket.issue_id} issue_identifier=#{Map.get(ticket, :identifier)} " <>
          "run_id=#{run.run_id} base_branch=#{run.base_branch} last_fetched_at=#{fetched_at || "never"}: #{error}"
      )
    end
  end

  defp content_type(conn, service) do
    if get_req_header(conn, "content-type") == ["application/x-#{service}-request"],
      do: :ok,
      else: {:error, conn, 415, "Content-Type application/x-#{service}-request is required"}
  end

  defp spool_body(conn, spool, limit) do
    File.open!(spool, [:write, :binary, :raw], &write_body(conn, &1, limit, 0))
  end

  defp write_body(conn, file, limit, size) do
    {status, data, conn} = read_body(conn, length: @read_bytes)
    size = size + byte_size(data)

    cond do
      size > limit -> {:error, conn, 413, "The request body is over #{limit} bytes"}
      status == :more -> write_chunk(file, data, fn -> write_body(conn, file, limit, size) end)
      true -> write_chunk(file, data, fn -> {:ok, conn, size} end)
    end
  end

  defp write_chunk(file, data, next) do
    :ok = :file.write(file, data)
    next.()
  end

  defp answer(conn, run, %{service: "git-upload-pack"} = request), do: run_backend(conn, run, request, &stream_response/2)

  defp answer(conn, run, %{service: "git-receive-pack", stdin: spool} = request) do
    with {:ok, updates, capabilities} <- parse_commands(read_commands(spool), [], []),
         :ok <- guard(run, updates, capabilities) do
      # The Mac's Code Review workspace of the ticket may have the branch checked out, which makes
      # `git receive-pack` refuse to move it (`RepoClone.detach_workspaces/2`).
      # The branch stays locked until GitHub took it or the move is undone (`catch_up/4`).
      RepoClone.with_branch_lock(run.clone, run.spec.repo.branch, fn -> push(conn, run, request, {updates, capabilities}) end)
    else
      {:malformed, reason} -> send_resp(conn, 400, "Malformed receive-pack request: " <> reason)
      {:refused, updates, capabilities, reason} -> refuse_push(conn, updates, capabilities, reason)
    end
  end

  defp push(conn, run, request, {updates, _capabilities} = commands) do
    Enum.each(updates, fn {_old, _new, ref} -> RepoClone.detach_workspaces(run.clone, ref) end)
    run_backend(conn, run, request, &finish_push(&1, &2, run, commands))
  end

  defp guard(%{spec: spec}, updates, capabilities) do
    with {:refused, reason} <- check_push(spec, updates), do: {:refused, updates, capabilities, reason}
  end

  defp read_commands(spool) do
    case File.open!(spool, [:read, :binary, :raw], &:file.read(&1, @commands_bytes)) do
      {:ok, data} -> data
      :eof -> ""
    end
  end

  # The pkt-lines of a push up to its flush: optional `shallow <id>` lines, then `<old> <new> <ref>`,
  # the first with the client's capabilities after a NUL.
  defp parse_commands(@flush <> _rest, updates, capabilities), do: {:ok, Enum.reverse(updates), capabilities}

  defp parse_commands(<<length::binary-size(4), rest::binary>>, updates, capabilities) do
    with {size, ""} when size > 4 <- Integer.parse(length, 16),
         <<line::binary-size(size - 4), rest::binary>> <- rest do
      parse_line(String.trim_trailing(line, "\n"), rest, updates, capabilities)
    else
      _malformed -> {:malformed, "a pkt-line is cut short or has no valid length"}
    end
  end

  defp parse_commands(_data, _updates, _capabilities), do: {:malformed, "the commands end without a flush"}

  defp parse_line("shallow " <> _id, rest, updates, capabilities), do: parse_commands(rest, updates, capabilities)

  defp parse_line(line, rest, updates, capabilities) do
    [command | listed] = String.split(line, "\0", parts: 2)

    case Regex.run(@command, command, capture: :all_but_first) do
      [old, new, ref] -> parse_commands(rest, [{old, new, ref} | updates], capabilities ++ Enum.flat_map(listed, &String.split/1))
      nil -> {:malformed, "a line is not a ref update"}
    end
  end

  # `git http-backend` with the request as CGI, reading the body from `stdin` (a file), in an
  # environment of its own: nothing of Symphony's is passed on. What git prints on its standard error
  # is kept in a file until it ends, for `log_failure/3`.
  defp run_backend(conn, run, request, answer) do
    stderr = Path.join(System.tmp_dir!(), "symphony-run-git-stderr-#{System.unique_integer([:positive])}")

    try do
      run_backend(conn, run, request, answer, stderr)
    after
      File.rm(stderr)
    end
  end

  defp run_backend(conn, run, request, answer, stderr) do
    environment = backend_environment(conn, run, request)

    inherited =
      for {name, _value} <- System.get_env(), not List.keymember?(environment, name, 0), do: {to_charlist(name), false}

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        args: ["-c", ~s(exec "$0" http-backend 2> "$2" < "$1"), git_executable(), request.stdin, stderr],
        env: inherited ++ Enum.map(environment, fn {name, value} -> {to_charlist(name), to_charlist(value)} end)
      ])

    backend = %{port: port, run: run, service: request.service, stderr: stderr}

    case read_head(port, "") do
      {:ok, {{status, _headers}, _body} = head} ->
        answer.(conn, {Map.put(backend, :status, status), head})

      {:error, exit_status} ->
        log_failure(backend, "none", exit_status)
        send_resp(conn, 502, "git http-backend failed")
    end
  end

  defp backend_environment(conn, %{clone: clone} = run, request) do
    config = Enum.with_index(@backend_config ++ visible_refs(run))

    [
      {"PATH", System.get_env("PATH", "/usr/bin:/bin")},
      {"GIT_PROJECT_ROOT", clone},
      {"GIT_HTTP_EXPORT_ALL", "1"},
      {"GIT_CONFIG_GLOBAL", "/dev/null"},
      {"GIT_CONFIG_SYSTEM", "/dev/null"},
      {"GIT_TERMINAL_PROMPT", "0"},
      {"REQUEST_METHOD", request.method},
      {"PATH_INFO", request.path_info},
      {"QUERY_STRING", request.query},
      {"CONTENT_TYPE", "application/x-#{request.service}-request"},
      {"CONTENT_LENGTH", Integer.to_string(request.size)},
      {"HTTP_CONTENT_ENCODING", content_encoding(conn, request.service)},
      {"HTTP_GIT_PROTOCOL", conn |> get_req_header("git-protocol") |> Enum.find("", &Regex.match?(@protocol, &1))},
      {"GIT_CONFIG_COUNT", Integer.to_string(length(config))}
    ] ++
      Enum.flat_map(config, fn {{key, value}, index} -> [{"GIT_CONFIG_KEY_#{index}", key}, {"GIT_CONFIG_VALUE_#{index}", value}] end)
  end

  # A run sees its own branch and the base branch, here and on GitHub, and no other ticket's.
  # The parts of its own pushes too, so a push in parts sends each part's objects once.
  defp visible_refs(%{spec: %{repo: %{branch: branch}}, base_branch: base}) do
    shown = for name <- Enum.uniq([branch, base]), prefix <- ["refs/heads/", "refs/remotes/origin/"], do: {"transfer.hideRefs", "!" <> prefix <> name}
    [{"transfer.hideRefs", "refs/"} | shown] ++ [{"transfer.hideRefs", "!" <> parts(branch)}]
  end

  # A fetch's body may be gzipped; a push's is read as the bytes its commands were parsed from.
  defp content_encoding(conn, "git-upload-pack"), do: conn |> get_req_header("content-encoding") |> List.first("")
  defp content_encoding(_conn, "git-receive-pack"), do: ""

  defp git_executable, do: Application.get_env(:symphony_elixir, :remote_runs_git_executable) || System.find_executable("git")

  # The CGI headers, up to the blank line, and the body bytes read with them.
  defp read_head(port, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, body] ->
        {:ok, {parse_head(head), body}}

      [_partial] ->
        receive do
          {^port, {:data, data}} -> read_head(port, buffer <> data)
          {^port, {:exit_status, status}} -> {:error, status}
        end
    end
  end

  defp parse_head(head) do
    headers = for line <- String.split(head, "\r\n"), [name, value] = String.split(line, ":", parts: 2), do: {String.downcase(name), String.trim(value)}
    {statuses, headers} = Enum.split_with(headers, &(elem(&1, 0) == "status"))
    status = Enum.find_value(statuses, 200, fn {_name, value} -> value |> String.slice(0, 3) |> String.to_integer() end)
    {status, headers}
  end

  defp stream_response(conn, {backend, {{status, headers}, body}}) do
    {:ok, conn} = conn |> put_headers(headers) |> send_chunked(status) |> chunk(body)
    stream_body(conn, backend)
  end

  defp stream_body(conn, %{port: port} = backend) do
    receive do
      {^port, {:data, data}} ->
        {:ok, conn} = chunk(conn, data)
        stream_body(conn, backend)

      {^port, {:exit_status, exit_status}} ->
        backend_ended(backend, exit_status)
        conn
    end
  end

  defp collect_body(%{port: port} = backend, body, keep_alive) do
    receive do
      {^port, {:data, data}} ->
        collect_body(backend, [body, data], keep_alive)

      {^port, {:exit_status, exit_status}} ->
        backend_ended(backend, exit_status)
        IO.iodata_to_binary(body)
    after
      TransferLimits.keep_alive_ms() ->
        keep_alive.()
        collect_body(backend, body, keep_alive)
    end
  end

  defp backend_ended(%{status: status}, 0) when status < 500, do: :ok
  defp backend_ended(%{status: status} = backend, exit_status), do: log_failure(backend, status, exit_status)

  # The client is told no more than the status, so git's own words are kept here or nowhere.
  defp log_failure(%{run: %{run_id: run_id, spec: %{ticket: ticket}}} = backend, status, exit_status) do
    {:ok, stderr} = with {:error, _unread} <- File.read(backend.stderr), do: {:ok, ""}
    said = stderr |> String.replace_invalid() |> String.split("\n", trim: true) |> Enum.join("; ")
    reason = if said == "", do: "git gave no reason", else: said |> without_credentials() |> String.slice(0, @stderr_words_max)

    Logger.error(
      "git http-backend failed issue_id=#{ticket.issue_id} issue_identifier=#{Map.get(ticket, :identifier)} repo_key=#{ticket.repo_key} " <>
        "run_id=#{run_id} service=#{backend.service} status=#{status} exit_status=#{exit_status} reason=#{reason}"
    )
  end

  defp without_credentials(words), do: String.replace(words, ~r{//[^/\s]+@}, "//")

  defp put_headers(conn, headers), do: Enum.reduce(headers, conn, fn {name, value}, conn -> put_resp_header(conn, name, value) end)

  # The branch git moved goes on to GitHub before the client hears that its push was accepted. A
  # client reading a side band (every git asks for one) gets the answer's head at once and an empty
  # packet every `TransferLimits.keep_alive_ms/0` until the outcome, so the wait never reaches
  # Cloudflare's 100 s; another gets the whole answer at the end.
  defp finish_push(conn, {backend, {{status, headers}, body}}, run, {updates, capabilities}) do
    if side_band?(capabilities) do
      conn = conn |> put_headers(headers) |> send_chunked(status)
      keep_alive = fn -> {:ok, _conn} = chunk(conn, @keep_alive) end
      response = collect_body(backend, body, keep_alive)
      outcome = kept_alive(Task.async(fn -> settle(run, response, updates) end), keep_alive)
      {:ok, conn} = chunk(conn, answer_body(outcome, updates, capabilities))
      conn
    else
      response = collect_body(backend, body, fn -> :ok end)
      run |> settle(response, updates) |> answer_whole(conn, {status, headers}, {updates, capabilities})
    end
  end

  defp answer_whole({:accepted, response}, conn, {status, headers}, _commands), do: conn |> put_headers(headers) |> send_resp(status, response)
  defp answer_whole({:refused, reason}, conn, _head, {updates, capabilities}), do: refuse_push(conn, updates, capabilities, reason)

  defp kept_alive(task, keep_alive) do
    case Task.yield(task, TransferLimits.keep_alive_ms()) do
      {:ok, outcome} ->
        outcome

      nil ->
        keep_alive.()
        kept_alive(task, keep_alive)
    end
  end

  defp answer_body({:accepted, response}, _updates, _capabilities), do: response
  defp answer_body({:refused, reason}, updates, capabilities), do: refusal_body(updates, capabilities, reason)

  # Only the branch goes on to GitHub; a part of a push stays in Symphony's clone.
  defp settle(%{spec: %{repo: %{branch: branch}}} = run, response, updates) do
    case Enum.find(updates, fn {_old, new, ref} -> ref == "refs/heads/" <> branch and current_id(run.clone, ref) == new end) do
      nil -> {:accepted, response}
      update -> push_to_github(run, update, response)
    end
  end

  defp push_to_github(%{spec: %{repo: %{branch: branch}}} = run, {_old, new, ref} = update, response) do
    pushed = current_id(run.clone, "refs/heads/#{branch}")

    case GitHub.push_branch_to_origin(push_context(run), run.clone, branch, push_options(run)) do
      {:ok, _output} ->
        record(run, "git.pushed", %{run_id: run.run_id, branch: branch, head: pushed}, {:info, "pushed"})
        drop_parts(run.clone, branch)
        {:accepted, response}

      {:error, reason} ->
        undone = undo_update(run.clone, update)
        error = reason |> inspect() |> String.slice(0, @error_max)
        payload = %{run_id: run.run_id, branch: branch, head: new, error: error, reason: refused_reason(reason)}
        record(run, "git.push_failed", payload, {:error, "failed undone=#{undone} reason=#{error}"})
        {:refused, "#{ref} was not updated: " <> describe_refusal(reason)}
    end
  end

  # The refusal as the ticket's timeline says it.
  defp refused_reason({:protected_paths_changed, files}) when is_list(files),
    do: "Push refused: #{Enum.join(files, ", ")} #{if match?([_one], files), do: "is", else: "are"} protected"

  defp refused_reason(reason), do: "Push refused: " <> describe_refusal(reason)

  defp describe_refusal({:protected_paths_changed, files}),
    do:
      "it changes protected paths (#{Enum.join(files, ", ")}). Drop those changes, or ask the Director with " <>
        "your question tool, an option whose `unlocks` names them; the Director's pick lets the push through"

  defp describe_refusal({:manifest_invalid, problems}),
    do:
      "Symphony does not take its .symphony/manifest.yml, and would start no run of the repository once it merged: " <>
        "#{Enum.join(problems, "; ")}. Fix each, check the file with your manifest check tool, commit and push again"

  defp describe_refusal({:secret_lines_added, secret_lines}), do: AddedSecrets.refusal(secret_lines)

  defp describe_refusal({:push_check_required, _why, %{"head" => head}}),
    do: "the push check is not proved: the run's #{Enum.join(@check_steps, " and ")} steps have not passed at #{head}"

  defp describe_refusal({:git_failed, _args, _status, output}), do: "Symphony could not push it to GitHub: #{github_words(output)}"
  defp describe_refusal(_reason), do: "Symphony could not push it to GitHub"

  # What GitHub said of a push it refused (its `remote:` lines and the ref's rejection), else why git
  # failed, on one line that fits a side band, with no credential of a URL.
  defp github_words(output) do
    said = for line <- String.split(output, "\n"), [_line, words] <- [Regex.run(~r/^(?:remote:| ! \[(?:remote )?rejected\])\s*(\S.*)$/, line)], do: String.trim(words)
    words = if said == [], do: RepoClone.git_error(output), else: said |> Enum.join("; ") |> without_credentials()
    String.slice(words, 0, @github_words_max)
  end

  # The session `github_push_branch` would have: the run's ticket, Symphony's clone as the workspace,
  # and the clone's own `origin` as the only URL the push may go to.
  defp push_context(%{spec: %{ticket: ticket}, clone: clone, origin_url: origin_url}) do
    %{
      issue_id: ticket.issue_id,
      issue: %{id: ticket.issue_id, identifier: Map.get(ticket, :identifier)},
      workspace: clone,
      command_security: %{workspace: clone, origin_url: origin_url}
    }
  end

  defp push_options(%{spec: %{ticket: ticket}} = run) do
    unlocked = %{id: ticket.issue_id, identifier: Map.get(ticket, :identifier)} |> PathUnlock.grants() |> PathUnlock.paths()
    git_runner = Application.get_env(:symphony_elixir, :remote_runs_github_git_runner)
    [unlocked_paths: unlocked, proved_heads: proved_heads(run), git_runner: git_runner]
  end

  # The heads at which the run's check steps all passed, from the steps the run reported
  # (`step.completed`): `fast_checks`, and `types` when the run's spec has it. A machine step that
  # had nothing to run there (no check of the manifest applies to the change, or it passed on the
  # same inputs before) counts as passed. Nothing the sandbox writes into the clone counts, nor an
  # agent's own word for a step.
  defp proved_heads(%{run_id: run_id, spec: %{ticket: ticket} = spec}) do
    required = Enum.filter(@check_steps, &(&1 == "fast_checks" or &1 in spec_step_ids(spec)))

    events = with {:error, _reason} <- TicketEvents.query(ticket.issue_id, types: ["step.completed"], run_id: run_id, limit: :all), do: []

    checked_heads(events, required)
  end

  @doc "The steps whose passes prove the repository's push check at a head (see the moduledoc)."
  @spec check_steps() :: [String.t()]
  def check_steps, do: @check_steps

  @doc """
  The heads at which every step of `required` passed or had nothing to run, from a run's
  `step.completed` events: the push gate's rule, which the runner reads too before it pushes
  (`SymphonyElixir.Runner.Walk`).
  """
  @spec checked_heads([map()], [String.t()]) :: [String.t()]
  def checked_heads(events, required) do
    events
    |> Enum.filter(&(is_binary(&1.head_sha) and checked?(&1.payload) and &1.payload[:step_id] in required))
    |> Enum.group_by(& &1.head_sha, & &1.payload[:step_id])
    |> Enum.filter(fn {_head, passed} -> Enum.all?(required, &(&1 in passed)) end)
    |> Enum.map(&elem(&1, 0))
  end

  defp checked?(%{outcome: "passed"}), do: true
  defp checked?(%{mode: "machine", outcome: outcome}), do: outcome in ["skipped", "empty"]
  defp checked?(_payload), do: false

  defp spec_step_ids(spec), do: spec |> Map.get(:steps, []) |> Enum.map(&Map.get(&1, :id))

  defp current_id(clone, ref) do
    {output, _status} = Workspace.safe_git(["rev-parse", "--verify", "--quiet", ref], cd: clone, stderr_to_stdout: true)
    String.trim(output)
  end

  # Moves the ref back to where it was, unless something moved it since.
  defp undo_update(clone, {old, new, ref}) do
    args = if zero_id?(old), do: ["update-ref", "-d", ref, new], else: ["update-ref", ref, old, new]
    {_output, status} = Workspace.safe_git(args, cd: clone, stderr_to_stdout: true)
    status == 0
  end

  defp record(%{run_id: run_id, spec: %{ticket: ticket}}, type, payload, {level, outcome}) do
    result = TicketEvents.record(ticket.repo_key, ticket.issue_id, type, payload, run_id: run_id)

    Logger.log(
      level,
      "remote_runs.git_push issue_id=#{ticket.issue_id} issue_identifier=#{Map.get(ticket, :identifier)} repo_key=#{ticket.repo_key} " <>
        "run_id=#{run_id} branch=#{payload.branch} head_sha=#{payload.head} recorded=#{match?({:ok, _event}, result)} outcome=#{outcome}"
    )
  end

  # git's own answer to a refused push: `unpack ok`, then `ng <ref> <reason>` for every update, on
  # side band 1 with the reason on band 2 when the client asked for a side band.
  defp refuse_push(conn, updates, capabilities, reason) do
    conn
    |> put_resp_header("content-type", "application/x-git-receive-pack-result")
    |> put_resp_header("cache-control", "no-cache")
    |> send_resp(200, refusal_body(updates, capabilities, reason))
  end

  defp refusal_body(updates, capabilities, reason) do
    report = pkt_line("unpack ok\n") <> Enum.map_join(updates, fn {_old, _new, ref} -> pkt_line("ng #{ref} #{reason}\n") end) <> @flush
    if side_band?(capabilities), do: band(2, "error: #{reason}\n") <> band(1, report) <> @flush, else: report
  end

  defp side_band?(capabilities), do: Enum.any?(capabilities, &(&1 in ["side-band", "side-band-64k"]))

  defp band(number, <<piece::binary-size(@band_bytes), rest::binary>>) when rest != "", do: band(number, piece) <> band(number, rest)
  defp band(number, data), do: pkt_line(<<number>> <> data)

  defp pkt_line(data), do: (byte_size(data) + 4) |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(4, "0") |> Kernel.<>(data)

  defp zero_id?(id), do: String.trim(id, "0") == ""
end
