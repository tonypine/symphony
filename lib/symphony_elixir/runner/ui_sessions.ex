defmodule SymphonyElixir.Runner.UiSessions do
  @moduledoc """
  A QA pass's UI sessions in the runner, or a coding run's that looks at its web app (no
  `qa_verdict` there, `verdict: false`): the process that owns them and runs the QA tools
  (`SymphonyElixir.Runner.UiTools`) one call at a time, for the whole pass, across the agent's
  turns. Each call's evidence (pictures, trees, reports, the gap list, environment faults) is handed
  to `keep_evidence` as it is gathered.

  `close/2` ends the pass: every app it started is stopped, every session closed, and the host agent
  asked whether what they left on the host is gone (`end_pass/2`), before the pass's result is
  answered. The pass is then one of three things (`SymphonyElixir.Runner.UiTools.settle_end/2`): closed
  and checked; an app still running, a `not_closed` fault of the result and a note on the ticket; or not
  checked, a note with why. A process that ends any other way (its owner gone) ends the pass the same way.

  It also serves `qa_verdict` (`SymphonyElixir.QaAgent.Verdict`), the tool that ends the pass: a
  verdict it can read is held, the last one the agent recorded winning, and one it cannot read
  answers the agent why, so it fixes it in the same turn. `pass_result/1` reads what the pass came
  to: the verdict held, the gaps the adapters met, the ids of the evidence `keep_evidence` kept and
  whether an app was started; the runner reports it in the run's `run.finished`
  (`SymphonyElixir.Runner.Walk`).

  `open_session/2` opens the session of one product's adapter, the one its manifest names
  (`ui.adapter`) or its platform's default (`SymphonyElixir.UiDriver.Registry`), at the tree the
  run spec carries (`adapters`). The host agent runs every adapter, so one place ends what a session
  started and looks for what it left, whichever the product: it fetches the adapter and starts it (as
  `symphony-desktop` in the host's desktop session for a desktop app, else in the run's sandbox),
  `POST /run/ui-session {adapter, tree, target, evidence_dir, pass_id}` on its socket
  (`agent_socket_path/1`), and relays its stdio over that connection once it answers `101`. The adapter
  speaks only once asked (`hello`), so nothing of its stream comes with the `101`. An adapter the host
  runs outside the sandbox (a desktop app's) writes its evidence on the host: the session's entry carries
  `fetch_evidence`, which reads a picture or report back through the agent (`fetch_evidence/3`) when it
  is not in the sandbox's evidence directory.

  The host lacking what the adapter needs is an `environment_fault` naming it, never a failure:
  the run carrying no tree of the adapter, the relay refusing to start it, or the adapter's
  `hello` answering one (with the grant it lacks).
  """

  use GenServer

  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.QaAgent.Verdict
  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.Runner.{AgentSocket, HeavySteps, QaEvidence, SecretRedaction, UiTools}
  alias SymphonyElixir.UiDriver.{Registry, Session}

  @agent_socket "agent.sock"
  @desktop_socket "desktop.sock"
  @relay_path "/run/ui-session"
  @evidence_path "/run/ui-session/evidence"
  @end_path "/run/ui-session/end"
  # The adapters that keep a log in their evidence directory (adapters/README.md), and its name.
  @logging_adapters ~w(web-playwright)
  @adapter_log "adapter.log"
  # How much of the log an adapter_gone detail says: its last lines, at most this many characters.
  @log_tail_lines 8
  @log_tail_max 800
  # The host waits for each adapter's end and its own sweep, 40 s at most (`host_agent/internal/uisession/end.go`).
  @end_timeout_ms 45_000
  # How long `close/2` waits for each thing the process may be doing before it ends it: a tool call in
  # progress, cut short; then the apps' stops and their environments'; then the host's answer. The
  # runner's wait for a stopped walk is longer than all of them (`SymphonyElixir.Runner`).
  @close_waits_ms %{calling: 5_000, stopping: 30_000, asking_host: 50_000}
  @no_result %{verdict: nil, gaps: [], evidence: [], app_started: false, faults: []}

  @doc """
  Starts the pass's sessions. Options: `UiTools.new/1`'s (`manifest`, `workspace`,
  `evidence_directory`, `secrets`, `toolchain`, ...), `keep_evidence` (called with each call's
  evidence; the artifact ids it answers are the pass's evidence), `name`, and for `open_session/2`: `adapters` (the run spec's),
  `agent_socket` and `pass_id` (the QA pass every relayed session request names, so the host can
  tell one pass's sessions from another's), and `verdict` (false for a coding run's sessions, which
  neither list nor take `qa_verdict`; true by default). `open_session` replaces `open_session/2`, and `end_pass`
  (`(-> UiTools.host_end())`) `end_pass/2` (tests).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options) do
    GenServer.start_link(__MODULE__, options, Keyword.take(options, [:name]))
  end

  @doc """
  Starts the pass's sessions as `start_link/1` does, outside the caller's links: they outlive the process
  that starts them, until `close/2` or the end of `owner` (an option, a pid). `announce` (an option)
  is called with their pid before anything else, so the owner knows them however the start ends.
  """
  @spec start(keyword()) :: GenServer.on_start()
  def start(options), do: GenServer.start(__MODULE__, options)

  @doc """
  Ends the pass (see the moduledoc) and answers what it came to, the process gone. A tool call in
  progress is cut short, and so are stops that do not end in time (`close_waits_ms`, by what the process is
  doing: `calling`, `stopping`, `asking_host`): what the pass had come to before stands, and the host
  says what its sessions left. So it does for a process that had ended before, whose result is gone.
  Options besides: `agent_socket`, `pass_id`, `keep_evidence` and `end_pass`, as `start_link/1`'s.
  """
  @spec close(pid(), keyword()) :: pass_result()
  def close(server, options \\ []) do
    waits = Map.merge(@close_waits_ms, Keyword.get(options, :close_waits_ms, %{}))

    case server |> :gen_server.send_request(:close) |> await_closed(server, doing(server), waits) do
      {:ok, result} -> result
      {:cut, doing} -> end_cut_short(server, doing, options)
      :gone -> end_without_sessions("the pass's UI sessions had ended before they were closed", options)
    end
  end

  @doc "The longest `close/2` may take, in ms: who waits for it waits longer (`SymphonyElixir.Runner`)."
  @spec longest_close_ms() :: pos_integer()
  def longest_close_ms, do: @close_waits_ms |> Map.values() |> Enum.sum()

  defp await_closed(request, server, doing, waits) do
    case :gen_server.wait_response(request, Map.fetch!(waits, doing)) do
      {:reply, result} ->
        {:ok, result}

      {:error, _gone} ->
        :gone

      :timeout ->
        case doing(server) do
          ^doing -> {:cut, doing}
          next -> await_closed(request, server, next, waits)
        end
    end
  end

  # What the process is doing and the pass as it was before it, which it tells in its dictionary: it
  # answers no call while it works.
  defp doing(server), do: server |> told() |> Map.get(:doing, :calling)

  defp told(server) do
    {:dictionary, dictionary} = Process.info(server, :dictionary) || {:dictionary, []}
    dictionary |> List.keyfind(__MODULE__, 0, {__MODULE__, %{}}) |> elem(1)
  end

  defp tell(told), do: Process.put(__MODULE__, Map.merge(Process.get(__MODULE__, %{}), told))

  @cut_short %{
    calling: "its UI sessions were ended in the middle of a tool call",
    stopping: "its apps did not stop in time",
    asking_host: "its UI sessions were ended while its host was asked"
  }

  defp end_cut_short(server, doing, options) do
    told = told(server)
    monitor = Process.monitor(server)
    Process.exit(server, :kill)

    receive do
      {:DOWN, ^monitor, :process, _pid, _reason} -> :ok
    end

    case told do
      %{state: state} ->
        tools = %{state.tools | relayed?: state.tools.relayed? or told[:relaying?] == true}
        result(settle_cut_short(%{state | tools: tools}, doing))

      _untold ->
        end_without_sessions(@cut_short[doing], options)
    end
  end

  # Asked once already, for as long as it may take, the host is not asked again.
  defp settle_cut_short(state, :asking_host), do: settle(state, {:not_checked, "the host agent did not answer in time"})

  defp settle_cut_short(state, doing) do
    tools = UiTools.abandon(state.tools, @cut_short[doing])
    settle(%{state | tools: tools}, if(tools.relayed?, do: state.end_pass.(), else: :not_asked))
  end

  # Nothing of the pass is known but what its host says.
  defp end_without_sessions(why, options) do
    keep_evidence = Keyword.get(options, :keep_evidence, fn _evidence -> [] end)

    case end_pass(options).() do
      :closed ->
        @no_result

      {:not_closed, detail} ->
        keep_evidence.([%{kind: :fault, label: "the pass: #{why}: #{detail}"}])
        %{@no_result | faults: [%{kind: "not_closed", product: "the pass", detail: "#{why}: #{detail}"}]}

      not_checked ->
        host_why = for {:not_checked, host_why} <- [not_checked], do: "; " <> host_why
        keep_evidence.([%{kind: :note, label: "whether the app is closed was not checked: #{why}#{host_why}"}])
        @no_result
    end
  end

  defp end_pass(options), do: Keyword.get(options, :end_pass, fn -> end_pass(options[:agent_socket], options[:pass_id]) end)

  @doc """
  Asks the host agent on `socket`, once pass `pass_id`'s sessions are closed, whether all they started
  is: `POST /run/ui-session/end {pass_id}`, answered when each adapter has ended and the desktop was
  swept and given back. Only a host that looked answers `:closed`: one that says it did not, an agent
  older than the request and one that gives no answer are `{:not_checked, why}`.
  """
  @spec end_pass(Path.t() | nil, String.t() | nil) :: UiTools.host_end()
  def end_pass(socket, pass_id) when is_binary(socket) and is_binary(pass_id) do
    asked = AgentSocket.request(socket, "POST", @end_path, %{pass_id: pass_id}, timeout_ms: @end_timeout_ms)

    with {:ok, 200, body} <- asked,
         {:ok, %{"closed" => closed?} = answer} <- Jason.decode(body) do
      case {closed?, answer["checked"]} do
        {true, true} -> :closed
        {true, _not_checked} -> {:not_checked, "the host did not look (#{answer["detail"] || "it does not say why"})"}
        {_still_running, _checked} -> {:not_closed, "on its host, #{answer["detail"]}"}
      end
    else
      {:ok, 404, _body} -> {:not_checked, "the host agent is older than this runner and does not check (HTTP 404 to #{@end_path})"}
      {:ok, status, body} -> {:not_checked, "the host agent refused #{@end_path} (HTTP #{status}): #{String.trim(body)}"}
      {:error, {_kind, _detail} = reason} -> {:not_checked, "the host agent did not say: #{FailureCause.describe(reason)}"}
      _unreadable -> {:not_checked, "the host agent's answer to #{@end_path} could not be read"}
    end
  end

  def end_pass(_socket, _pass_id), do: :not_asked

  @doc "Runs one QA tool in the pass."
  @spec call_tool(GenServer.server(), String.t(), map() | nil) :: UiTools.tool_result()
  def call_tool(server, name, arguments), do: GenServer.call(server, {:call_tool, name, arguments}, :infinity)

  @doc """
  Runs one QA tool in the pass and keeps none of what it shows: Symphony's own use of a tool (the
  stepped pass drawing the catalog to compare it, `SymphonyElixir.Runner.QaStepDriver`) is not
  evidence until it chooses to keep it. Its files stay where the tool wrote them.
  """
  @spec call_tool_unkept(GenServer.server(), String.t(), map() | nil) :: UiTools.tool_result()
  def call_tool_unkept(server, name, arguments), do: GenServer.call(server, {:call_tool_unkept, name, arguments}, :infinity)

  @doc "Symphony's own start of the pass's app (`SymphonyElixir.Runner.UiTools.start_app/2`)."
  @spec start_app(GenServer.server(), map()) :: UiTools.tool_result()
  def start_app(server, arguments), do: GenServer.call(server, {:start_app, arguments}, :infinity)

  @doc "Symphony's own list of the catalog, with what each entry is drawn from (`SymphonyElixir.Runner.UiTools.list_entries/2`)."
  @spec list_entries(GenServer.server(), map()) :: UiTools.tool_result()
  def list_entries(server, arguments), do: GenServer.call(server, {:list_entries, arguments}, :infinity)

  @doc """
  Symphony's own draw of catalog entries (`SymphonyElixir.Runner.UiTools.draw_entries/2`), kept as
  evidence no more than `call_tool_unkept/3`'s are.
  """
  @spec draw_entries(GenServer.server(), map()) :: UiTools.tool_result()
  def draw_entries(server, arguments), do: GenServer.call(server, {:draw_entries, arguments}, :infinity)

  @doc "Symphony's own opening of the place a check starts from (`SymphonyElixir.Runner.UiTools.open_place/2`), its picture kept as evidence."
  @spec open_place(GenServer.server(), map()) :: UiTools.tool_result()
  def open_place(server, arguments), do: GenServer.call(server, {:open_place, arguments}, :infinity)

  @doc "Symphony's own check of the app's places (`SymphonyElixir.Runner.UiTools.check_places/2`), kept as evidence no more than a draw is."
  @spec check_places(GenServer.server(), map()) :: UiTools.tool_result()
  def check_places(server, arguments), do: GenServer.call(server, {:check_places, arguments}, :infinity)

  @doc """
  The `qa_verdict` the agent recorded since the last take, read as `SymphonyElixir.QaAgent.Verdict.from_map/1`
  reads it, and forgets it: a stepped pass takes the review's verdict after its turn, and a verdict
  any other turn recorded is not the pass's. Nil when none was recorded.
  """
  @spec take_verdict(GenServer.server()) :: map() | nil
  def take_verdict(server), do: GenServer.call(server, :take_verdict)

  @doc """
  Keeps on the ticket the files of the evidence folder that `entries` name and that are not kept yet
  as they are now (`SymphonyElixir.Runner.QaEvidence.named_files/2`). It answers the entries that name
  a file the ticket has, wherever the file was kept from and whether it is still there, and the files
  it could not keep, each with why. The ticket is told of those too.
  """
  @spec keep_files(GenServer.server(), [term()]) :: %{kept: [String.t()], refused: [refused_file()]}
  def keep_files(server, entries), do: GenServer.call(server, {:keep_files, entries}, :infinity)

  @doc """
  The evidence `entries` that name no file, neither one in the evidence folder now nor one the ticket has
  (`keep_files/2`). It only looks: nothing is kept, and the ticket is told nothing.
  """
  @spec entries_without_file(GenServer.server(), [term()]) :: [term()]
  def entries_without_file(server, entries), do: GenServer.call(server, {:entries_without_file, entries})

  @typedoc "A file that could not be kept on the ticket, by its path in the evidence folder, and why."
  @type refused_file :: {String.t(), String.t()}

  @doc "The directory the pass's tools write their files to, which their answers' paths are relative to."
  @spec evidence_directory(GenServer.server()) :: Path.t()
  def evidence_directory(server), do: GenServer.call(server, :evidence_directory)

  @typedoc """
  What a pass came to (`pass_result/1`): the `qa_verdict` arguments it holds (nil while the agent
  recorded none), its gaps as `%{tool, adapter, reason}`, the ids of the evidence it kept, whether
  an app was started, and what its host could not give its products (`UiTools.faults/1`).
  """
  @type pass_result :: %{verdict: map() | nil, gaps: [gap()], evidence: [String.t()], app_started: boolean(), faults: [UiTools.fault()]}

  @typedoc "A tool the pass's adapter does not offer: never a finding."
  @type gap :: %{tool: String.t(), adapter: String.t(), reason: String.t()}

  @doc "What the pass came to so far (`t:pass_result/0`)."
  @spec pass_result(GenServer.server()) :: pass_result()
  def pass_result(server), do: GenServer.call(server, :pass_result)

  @doc "The pass's QA tools and `qa_verdict`, as MCP tool specs naming its evidence directory (`UiTools.tools/1`)."
  @spec tools(GenServer.server()) :: [map()]
  def tools(server), do: GenServer.call(server, :tools)

  @doc """
  The host agent's socket beside the runner's control socket `control_path`: `agent.sock` where the
  host serves one (a Linux host), else the desktop socket (a macOS host, whose sandbox profile
  reaches that one socket only, and which answers UI sessions as well as desktop jobs).
  """
  @spec agent_socket_path(Path.t()) :: Path.t()
  def agent_socket_path(control_path) do
    agent_socket = Path.join(Path.dirname(control_path), @agent_socket)
    if File.exists?(agent_socket), do: agent_socket, else: Path.join(Path.dirname(control_path), @desktop_socket)
  end

  @impl true
  def init(options) do
    Process.flag(:trap_exit, true)
    if announce = Keyword.get(options, :announce), do: announce.(self())
    owner = with owner when is_pid(owner) <- Keyword.get(options, :owner), do: Process.monitor(owner)
    open_session = Keyword.get(options, :open_session, &open_session(&1, options))
    # The app environment asks the host agent which process holds a port its server needs (macOS).
    app_options = Keyword.get(options, :app_options, []) ++ [agent_socket: Keyword.get(options, :agent_socket)]
    tools = UiTools.new(options |> Keyword.put(:open_session, open_session) |> Keyword.put(:app_options, app_options))
    keep_evidence = Keyword.get(options, :keep_evidence, fn _evidence -> [] end)
    state = %{tools: tools, keep_evidence: keep_evidence, end_pass: end_pass(options), owner: owner, closed?: false}
    state = Map.put(state, :verdict?, Keyword.get(options, :verdict, true))
    {:ok, told_idle(Map.merge(state, %{verdict: nil, evidence: [], kept_files: %{}, kept_sources: %{}, app_started: false}))}
  end

  # The pass as it is now, for a closer that has to end the process in its next call (`close/2`).
  defp told_idle(state) do
    tell(%{doing: :calling, state: state})
    state
  end

  @impl true
  def handle_call(:tools, _from, %{verdict?: false} = state), do: {:reply, UiTools.tools(state.tools.evidence_directory), state}

  def handle_call(:tools, _from, state) do
    folder = state.tools.evidence_directory
    {:reply, UiTools.tools(folder) ++ [QaEvidence.fill_prompt(Verdict.tool_spec(), folder)], state}
  end

  def handle_call(:close, _from, state) do
    state = end_the_pass(state)
    answer_waiting_closers(result(state))
    {:stop, :normal, result(state), state}
  end

  def handle_call(:pass_result, _from, state), do: {:reply, result(state), state}

  def handle_call(:take_verdict, _from, %{verdict: nil} = state), do: {:reply, nil, state}

  def handle_call(:take_verdict, _from, state) do
    {:ok, result} = Verdict.from_map(state.verdict)
    {:reply, result, told_idle(%{state | verdict: nil})}
  end

  def handle_call(:evidence_directory, _from, state), do: {:reply, state.tools.evidence_directory, state}

  def handle_call({:call_tool_unkept, name, arguments}, _from, state) do
    {result, tools} = UiTools.call(name, arguments, state.tools)
    {_evidence, tools} = UiTools.take_evidence(tools)
    {:reply, result, told_idle(%{state | tools: tools})}
  end

  def handle_call({:list_entries, arguments}, _from, state) do
    {result, tools} = UiTools.list_entries(arguments, state.tools)
    {:reply, result, told_idle(%{state | tools: tools})}
  end

  def handle_call({:draw_entries, arguments}, _from, state) do
    {result, tools} = UiTools.draw_entries(arguments, state.tools)
    {_evidence, tools} = UiTools.take_evidence(tools)
    {:reply, result, told_idle(%{state | tools: tools})}
  end

  def handle_call({:check_places, arguments}, _from, state) do
    {result, tools} = UiTools.check_places(arguments, state.tools)
    {_evidence, tools} = UiTools.take_evidence(tools)
    {:reply, result, told_idle(%{state | tools: tools})}
  end

  def handle_call({:open_place, arguments}, _from, state) do
    {result, tools} = UiTools.open_place(arguments, state.tools)
    {evidence, tools} = UiTools.take_evidence(tools)
    {_kept?, state} = hand_to_ticket(%{state | tools: tools}, evidence)
    {:reply, result, told_idle(state)}
  end

  def handle_call({:start_app, arguments}, _from, state) do
    {result, tools} = UiTools.start_app(arguments, state.tools)
    {:reply, result, told_idle(%{state | tools: tools, app_started: state.app_started or started?(result)})}
  end

  # A coding run looks at its app, and records no QA verdict: QA stays the independent check.
  def handle_call({:call_tool, "qa_verdict", _arguments}, _from, %{verdict?: false} = state) do
    detail = "{{tool:qa_verdict}} is a QA pass's tool: this run's pictures are not a QA result, and QA checks the change after the handoff."
    {:reply, %{"output" => Jason.encode!(%{"error" => %{"code" => "not_found", "detail" => detail}}), "success" => false}, state}
  end

  def handle_call({:call_tool, "qa_verdict", arguments}, _from, state) do
    case Verdict.from_map(arguments || %{}) do
      {:ok, result} ->
        # The files it names are on the ticket before the pass's folder goes, and named as the ticket names them.
        {_refused, state} = keep_named_files(state, QaEvidence.evidence_entries(arguments))
        verdict = QaEvidence.name_evidence(arguments, &label(state, &1))
        next = "Symphony holds the verdict and applies it when the run ends. Stop every app you started, then end your turn."
        {:reply, %{"output" => Jason.encode!(%{"recorded" => true, "verdict" => Atom.to_string(result.verdict), "next" => next}), "success" => true}, told_idle(%{state | verdict: verdict})}

      {:error, reason} ->
        detail = "The verdict was not recorded: " <> Verdict.describe_error(reason)
        {:reply, %{"output" => Jason.encode!(%{"error" => %{"code" => "invalid_verdict", "detail" => detail}}), "success" => false}, state}
    end
  end

  def handle_call({:call_tool, name, arguments}, _from, state) do
    {result, tools} = UiTools.call(name, arguments, state.tools)
    {evidence, tools} = UiTools.take_evidence(tools)
    {_kept?, state} = hand_to_ticket(%{state | tools: tools}, evidence)
    started = state.app_started or (name == "ui_start_app" and started?(result))
    {:reply, result, told_idle(%{state | app_started: started})}
  end

  def handle_call({:keep_files, entries}, _from, state) do
    {refused, state} = keep_named_files(state, entries)
    refused_files = Enum.map(refused, &elem(&1, 0))
    kept? = fn label -> is_map_key(state.kept_files, label) and label not in refused_files end
    kept = for entry <- entries, is_binary(entry), kept?.(label(state, entry)), do: entry
    {:reply, %{kept: kept, refused: refused}, told_idle(state)}
  end

  def handle_call({:entries_without_file, entries}, _from, state), do: {:reply, Enum.reject(entries, &names_file?(state, &1)), told_idle(state)}

  defp names_file?(state, entry) when is_binary(entry) do
    file = label(state, entry)
    is_map_key(state.kept_files, file) or File.regular?(Path.join(state.tools.evidence_directory, file))
  end

  defp names_file?(_state, _entry), do: false

  # The ticket keeps `evidence`; whether it kept every file of it, and the files it has now.
  defp hand_to_ticket(state, []), do: {true, state}

  defp hand_to_ticket(state, evidence) do
    ids = List.wrap(state.keep_evidence.(evidence))
    files = for %{kind: kind} = file <- evidence, kind not in [:fault, :note], into: %{}, do: {file.label, contents(file)}
    sources = for %{source: source, label: label} <- evidence, into: %{}, do: {source, label}
    state = %{state | evidence: state.evidence ++ ids}

    if length(ids) >= map_size(files),
      do: {true, %{state | kept_files: Map.merge(state.kept_files, files), kept_sources: Map.merge(state.kept_sources, sources)}},
      else: {false, state}
  end

  # What the ticket calls the file an evidence entry names: the label it was kept by, wherever it was
  # kept from, else its path in the evidence folder; an entry that names no file, as it is.
  defp label(state, entry) do
    path = Path.expand(String.trim(entry), state.tools.workspace)
    Map.get_lazy(state.kept_sources, path, fn -> QaEvidence.path_in(state.tools.evidence_directory, entry) end)
  end

  # An adapter writes each file once, under a name of its own; an agent's may be written again after it was kept.
  defp contents(%{contents: contents}), do: contents
  defp contents(%{path: _path}), do: :written_once
  defp contents(%{bytes: bytes}), do: :erlang.md5(bytes)

  defp keep_named_files(state, entries) do
    state.tools.evidence_directory
    |> QaEvidence.named_files(entries)
    |> Enum.reject(&kept?(state, &1))
    |> Enum.reduce({[], state}, fn file, {refused, state} ->
      case keep_named_file(state, file) do
        {:ok, state} -> {refused, state}
        {:refused, why, state} -> {refused ++ [{file, why}], state}
      end
    end)
  end

  # A file the ticket has is kept though it is gone from the folder; one written again is not.
  defp kept?(state, file) do
    case Map.fetch(state.kept_files, file) do
      {:ok, :written_once} -> true
      {:ok, contents} -> unchanged?(File.read(Path.join(state.tools.evidence_directory, file)), contents)
      :error -> false
    end
  end

  defp unchanged?({:ok, bytes}, contents), do: :erlang.md5(bytes) == contents
  defp unchanged?({:error, reason}, _contents), do: reason == :enoent

  defp keep_named_file(state, file) do
    {result, tools} = UiTools.call("ui_keep_file", %{"path" => Path.join(state.tools.evidence_directory, file)}, state.tools)
    {evidence, tools} = UiTools.take_evidence(tools)
    state = %{state | tools: tools}

    case hand_to_ticket(state, evidence) do
      {_kept?, state} when evidence == [] ->
        why = result["output"] |> Jason.decode!() |> get_in(["error", "detail"])
        state.keep_evidence.([%{kind: :note, label: "#{file}, named as evidence, could not be kept: #{why}"}])
        {:refused, why, state}

      {true, state} ->
        {:ok, state}

      # The ticket was told why as it refused the file (`RemoteSink.keep_ui_evidence/2`).
      {false, state} ->
        {:refused, "the ticket could not keep it, as its note says", state}
    end
  end

  # A second closer (the walk ended in the middle of the base's close) takes the same end.
  defp answer_waiting_closers(result) do
    receive do
      {:"$gen_call", from, :close} ->
        GenServer.reply(from, result)
        answer_waiting_closers(result)
    after
      0 -> :ok
    end
  end

  # Every app is stopped and every session closed before the host is asked, and the result is read after.
  defp end_the_pass(state) do
    tell(%{doing: :stopping})
    tools = UiTools.close(state.tools)
    state = keep_adapter_logs(told_idle(%{state | tools: tools}))
    tell(%{doing: :asking_host})
    host_end = if tools.relayed?, do: state.end_pass.(), else: :not_asked
    %{settle(state, host_end) | closed?: true}
  end

  # Each adapter log the pass's sessions wrote is kept on the ticket, so it stays once the sandbox is
  # gone; one that cannot be read back leaves a note saying why.
  defp keep_adapter_logs(state) do
    logs = Process.get({__MODULE__, :adapter_logs}, %{})
    Process.delete({__MODULE__, :adapter_logs})

    logs
    |> Map.values()
    |> Enum.reduce(state, fn log, state ->
      evidence =
        case read_adapter_log(log) do
          {:ok, bytes} -> [%{kind: :report, label: Path.basename(log.path), bytes: bytes}]
          {:error, why} -> [%{kind: :note, label: "the #{log.adapter} adapter's log could not be read back: #{why}"}]
        end

      state |> hand_to_ticket(evidence) |> elem(1)
    end)
  end

  defp settle(state, host_end) do
    {evidence, tools} = state.tools |> UiTools.settle_end(host_end) |> UiTools.take_evidence()
    if evidence != [], do: state.keep_evidence.(evidence)
    %{state | tools: tools}
  end

  defp started?(result), do: result["success"] == true and not refused?(result)

  # A start answered with an environment fault or a gap started nothing.
  defp refused?(%{"output" => output}) do
    case Jason.decode(output) do
      {:ok, %{"environment_fault" => _fault}} -> true
      {:ok, %{"gap" => _gap}} -> true
      _started -> false
    end
  end

  defp result(state) do
    gaps = for gap <- UiTools.gaps(state.tools), do: %{tool: gap["gap"], adapter: gap["adapter"], reason: gap["reason"]}
    %{verdict: state.verdict, gaps: gaps, evidence: state.evidence, app_started: state.app_started, faults: UiTools.faults(state.tools)}
  end

  @impl true
  def handle_info({:DOWN, owner, :process, _pid, _reason}, %{owner: owner} = state) when owner != nil, do: {:stop, :normal, state}
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{closed?: true}), do: :ok

  def terminate(_reason, state) do
    _ended = end_the_pass(state)
    :ok
  end

  @doc """
  Opens a session on `product`'s adapter (see the moduledoc). Options: `adapters`, `agent_socket`, `evidence_directory`, `pass_id` (the QA
  pass a relayed session request names, so the host can tell one pass's sessions from another's)
  `hello_timeout_ms`, and `heavy_asker` (`t:SymphonyElixir.Runner.HeavySteps.asker/0`) with the `manifest` and `subjects`:
  an Android session waits for its turn on the host.
  """
  @spec open_session(Product.t(), keyword()) :: UiTools.opened()
  def open_session(product, options) do
    with {:ok, adapter} <- adapter_name(product),
         {:ok, tree} <- adapter_tree(adapter, Keyword.get(options, :adapters, [])),
         {connect, evidence_source} = connect(product, adapter, tree, options),
         adapter_log = adapter_log(adapter, Keyword.fetch!(options, :evidence_directory), evidence_source),
         {:ok, session} <- open_in_its_turn(adapter, options, fn -> Session.open(connect, open_options(options, adapter_log)) end) do
      remember_log(adapter_log)
      hello = Session.hello(session)
      {:ok, Map.merge(%{session: session, adapter: adapter, capabilities: hello.capabilities}, evidence_source)}
    else
      {:error, reason} -> {:error, open_error(reason)}
    end
  end

  # An Android emulator loads its whole host, so its session waits for a heavy step's turn and keeps it until it ends. A
  # pass that drives a macOS app may hold the host's desktop, which another run's end-to-end tests wait for with their
  # turn taken: it does not wait.
  defp open_in_its_turn("android-" <> _tool, options, open) do
    case Keyword.get(options, :heavy_asker) do
      nil ->
        open.()

      asker ->
        turn = HeavySteps.take_turn("Android session", asker, at_once: drives_desktop?(options))
        opened = open.()
        with {:ok, session} <- opened, do: HeavySteps.keep_until_ended(turn, session)
        if not match?({:ok, _session}, opened), do: HeavySteps.give_back(turn)
        opened
    end
  end

  defp open_in_its_turn(_adapter, _options, open), do: open.()

  defp drives_desktop?(options) do
    subjects = Keyword.get(options, :subjects, [])
    Enum.any?(options[:manifest].products, &(&1.platform == :macos and (subjects == [] or &1.name in subjects)))
  end

  defp open_options(options, adapter_log), do: [owner: self(), log_tail: fn -> log_tail(adapter_log) end] ++ Keyword.take(options, [:hello_timeout_ms])

  # Where an adapter's log is read from: the evidence directory, in the sandbox, else the host's copy
  # of the pass's evidence (an adapter run outside the sandbox). Nil for an adapter that keeps none.
  defp adapter_log(adapter, folder, evidence_source) when adapter in @logging_adapters,
    do: %{adapter: adapter, path: Path.join(folder, @adapter_log), fetch: evidence_source[:fetch_evidence]}

  defp adapter_log(_adapter, _folder, _evidence_source), do: nil

  # The pass keeps each log its sessions wrote when it ends (`keep_adapter_logs/1`).
  defp remember_log(nil), do: :ok
  defp remember_log(log), do: Process.put({__MODULE__, :adapter_logs}, Map.put(Process.get({__MODULE__, :adapter_logs}, %{}), log.path, log))

  @typedoc "Where an adapter's log is read from: its path in the sandbox, else back from the host (`fetch`)."
  @type adapter_log :: %{
          required(:path) => Path.t(),
          required(:fetch) => (String.t() -> {:ok, binary()} | {:error, term()}) | nil,
          optional(:adapter) => String.t()
        }

  @doc """
  The adapter's log as the ticket may keep it: read from the sandbox's evidence directory, else back
  from the host (`fetch`), with the run's secrets taken out (`SecretRedaction.redact_file/2`).
  """
  @spec read_adapter_log(adapter_log()) :: {:ok, binary()} | {:error, String.t()}
  def read_adapter_log(%{path: path, fetch: fetch}) do
    read =
      case {File.read(path), fetch} do
        {{:ok, bytes}, _fetch} -> {:ok, bytes}
        {{:error, :enoent}, fetch} when is_function(fetch, 1) -> fetch.(Path.basename(path))
        {{:error, reason}, _fetch} -> {:error, reason}
      end

    case read do
      {:ok, bytes} -> SecretRedaction.redact_file(bytes, :text)
      {:error, :enoent} -> {:error, "#{Path.basename(path)} is not in the evidence directory"}
      {:error, reason} -> {:error, "#{Path.basename(path)}: #{FailureCause.describe(reason)}"}
    end
  end

  # The end of the log an adapter_gone detail says: its last lines, on one line.
  defp log_tail(nil), do: :none

  defp log_tail(log) do
    with {:ok, bytes} <- read_adapter_log(log) do
      lines = bytes |> String.split("\n", trim: true) |> Enum.take(-@log_tail_lines) |> Enum.join(" | ")
      {:ok, if(String.length(lines) > @log_tail_max, do: "…" <> SecretRedaction.last_characters(lines, @log_tail_max), else: lines)}
    end
  end

  defp adapter_name(%Product{ui: %Product.Ui{adapter: adapter}}) when is_binary(adapter), do: {:ok, adapter}

  defp adapter_name(%Product{name: name, platform: platform}) do
    case platform && Registry.default_for(Atom.to_string(platform)) do
      {:ok, %{name: adapter}} -> {:ok, adapter}
      _none -> {:error, {"no_adapter", "#{name} names no ui.adapter and its platform (#{platform || "none"}) has no default adapter"}}
    end
  end

  defp adapter_tree(adapter, adapters) do
    case Enum.find(adapters, &(&1["name"] == adapter)) do
      %{"tree" => tree} when is_binary(tree) -> {:ok, tree}
      _none -> {:error, {:environment_fault, %{detail: "the run carries no #{adapter} adapter for this host"}}}
    end
  end

  defp connect(product, adapter, tree, options) do
    socket = Keyword.get(options, :agent_socket)
    pass_id = Keyword.get(options, :pass_id)

    request = %{
      adapter: adapter,
      tree: tree,
      target: relayed_target(product),
      evidence_dir: Keyword.fetch!(options, :evidence_directory),
      pass_id: pass_id
    }

    # A closer that ends this process before the session is open still asks the host for the pass.
    tell(%{relaying?: true})
    {relay_connect(socket, request), relayed_evidence(socket, pass_id)}
  end

  defp relayed_evidence(socket, pass_id) when is_binary(socket) and is_binary(pass_id), do: %{fetch_evidence: &fetch_evidence(socket, pass_id, &1)}
  defp relayed_evidence(_socket, _pass_id), do: %{}

  @doc """
  Reads one file of pass `pass_id`'s evidence the host keeps (an adapter run outside the sandbox
  writes there), `name` relative to the pass's evidence folder:
  `GET /run/ui-session/evidence?pass=<pass_id>&name=<name>` on the host agent's `socket`.
  """
  @spec fetch_evidence(Path.t(), String.t(), String.t()) :: {:ok, binary()} | {:error, term()}
  def fetch_evidence(socket, pass_id, name) do
    query = URI.encode_query(%{"pass" => pass_id, "name" => name})

    case AgentSocket.request(socket, "GET", "#{@evidence_path}?#{query}", nil) do
      {:ok, 200, body} -> {:ok, body}
      {:ok, status, body} -> {:error, {:evidence_refused, status, String.trim(body)}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp relayed_target(%Product{ui: %Product.Ui{target: target}}), do: Map.new(target, fn {key, value} -> {Atom.to_string(key), value} end)
  defp relayed_target(_product), do: %{}

  @doc """
  The connect of a relayed session: `POST /run/ui-session` with `request` on the host agent's
  `socket`, then the connection itself once the agent answers `101`, with what came after the
  answer's headers (the adapter's first bytes, or how an adapter that died at once ended). Any
  other answer is `{:relay_refused, status, body}`.
  """
  @spec relay_connect(Path.t() | nil, map()) :: Session.connect()
  def relay_connect(socket, request) do
    fn ->
      with {:ok, connection} <- AgentSocket.connect(socket), do: request_session(connection, request)
    end
  end

  defp request_session(connection, request) do
    body = Jason.encode!(request)
    head = "POST #{@relay_path} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: #{byte_size(body)}\r\n\r\n"

    with :ok <- :gen_tcp.send(connection, head <> body),
         {:ok, 101, buffered} <- AgentSocket.read_answer(connection, "") do
      {:ok, connection, buffered}
    else
      other ->
        :gen_tcp.close(connection)
        refusal(other)
    end
  end

  defp refusal({:ok, status, body}), do: {:error, {:relay_refused, status, String.trim(body)}}
  defp refusal({:error, reason}), do: {:error, reason}

  defp open_error({:environment_fault, _fault} = fault), do: fault
  defp open_error({:relay_refused, status, body}), do: {:environment_fault, %{detail: "the host could not start the adapter (#{status}): #{body}"}}
  defp open_error({:agent_unreachable, detail}), do: {:environment_fault, %{detail: detail}}
  defp open_error({:relay_unanswered, _reason} = unanswered), do: {:environment_fault, %{detail: "the host agent did not answer the session request: #{FailureCause.describe(unanswered)}"}}
  defp open_error({:hello_failed, %{code: :environment_fault} = error}), do: {:environment_fault, error}
  defp open_error({:hello_failed, %{code: :adapter_gone, detail: detail}}), do: {"adapter_fault", "the adapter ended before it answered hello: #{detail}"}
  defp open_error({"no_adapter", _detail} = error), do: error
  defp open_error({:protocol_mismatch, detail}), do: {"adapter_fault", detail}
  defp open_error(reason), do: {"adapter_fault", "the adapter's session could not open: #{FailureCause.describe(reason)}"}
end
