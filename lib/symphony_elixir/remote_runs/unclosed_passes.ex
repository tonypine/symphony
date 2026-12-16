defmodule SymphonyElixir.RemoteRuns.UnclosedPasses do
  @moduledoc """
  The QA passes that left something on a host, as its reports carry them (`unclosed_passes`: `pass_id`,
  `state`, `holds_desktop`, `programs` and `detail`): those it ended by itself, their runner gone (a run
  cancelled, a runner that died), and the one whose app holds its desktop, which the host knows before it
  knows whether the runner is gone. A runner that is gone cannot say so on the ticket, so Symphony does, by
  the pass's `state`: a note on the ticket of its run when its app still runs (`still_running`), when no one could
  check (`not_checked`), and when what was said of it before is over (`gone`), each once. Gone is the
  host's to say: a report that names a pass no more says nothing of it. What holds the host's desktop
  stands in the host's own `status` too (`held_by/1`), whoever left it and whether its run is known or not.
  """

  require Logger

  alias SymphonyElixir.{RunStore, TicketEvents}

  # The pass of a change's base is its run's, with this added (`SymphonyElixir.Runner.QaSteps`).
  @base_suffix ".qa-base"
  @detail_max 2_000
  @held_by_max 200
  @states ~w(still_running not_checked gone)

  @typedoc "A pass as a report carries it; `pass_id` is nil for what no pass the host knows left."
  @type pass :: %{required(String.t()) => String.t() | boolean() | [String.t()] | nil}

  @doc "The `unclosed_passes` of a host's report; what is not a pass is dropped, nil when it has none."
  @spec read(term()) :: [pass()] | nil
  def read(passes) when is_list(passes) do
    read =
      for %{} = pass <- passes,
          detail = field(pass, :detail),
          is_binary(detail) and detail != "",
          field(pass, :state) in @states do
        pass_id = field(pass, :pass_id)
        pass_id = if is_binary(pass_id) and pass_id != "", do: pass_id
        programs = for program <- List.wrap(field(pass, :programs)), is_binary(program), do: program

        %{
          "pass_id" => pass_id,
          "state" => field(pass, :state),
          "holds_desktop" => field(pass, :holds_desktop) == true,
          "programs" => programs,
          "detail" => String.slice(detail, 0, @detail_max)
        }
      end

    if read != [], do: read
  end

  def read(_passes), do: nil

  defp field(pass, name), do: Map.get(pass, name, Map.get(pass, Atom.to_string(name)))

  @doc "What holds the desktop of a host whose last report is `last_report`, on one line; nil when nothing."
  @spec held_by(map() | nil) :: String.t() | nil
  def held_by(%{"unclosed_passes" => passes}) do
    case for(%{"holds_desktop" => true, "detail" => detail} <- passes, uniq: true, do: detail) do
      [] -> nil
      details -> details |> Enum.join("; ") |> String.split("\n", trim: true) |> Enum.join("; ") |> String.slice(0, @held_by_max)
    end
  end

  def held_by(_last_report), do: nil

  @doc """
  The programs that hold the desktop of a host whose last report is `last_report`, sorted: the same while one
  keeps coming back under another pid.
  """
  @spec holding_programs(map() | nil) :: [String.t()]
  def holding_programs(%{"unclosed_passes" => passes}),
    do: for(%{"holds_desktop" => true, "programs" => programs} <- passes, program <- programs, uniq: true, do: program) |> Enum.sort()

  def holding_programs(_last_report), do: []

  @doc """
  Tells the tickets of `host`'s passes what its last report says (see the moduledoc). A note that could not
  be recorded is logged.
  """
  @spec tell(map()) :: :ok
  def tell(%{last_report: %{"unclosed_passes" => passes}} = host) do
    name = Map.get(host, :name) || host.id

    for %{"pass_id" => pass_id} = pass when is_binary(pass_id) <- passes,
        do: note(pass_id, pass["state"], told(pass, name))

    :ok
  end

  def tell(_host), do: :ok

  defp told(%{"state" => "still_running", "detail" => detail} = pass, name) do
    held = if pass["holds_desktop"], do: " The host's desktop is given to no one until it is gone.", else: ""
    "An app of this ticket's QA pass still runs on host #{name}: #{detail}.#{held}"
  end

  defp told(%{"state" => "not_checked", "detail" => detail}, name),
    do: "Whether the app of this ticket's QA pass is closed on host #{name} was not checked: #{detail}"

  defp told(%{"state" => "gone"}, name), do: "Nothing this ticket's QA pass had left on host #{name} runs any more."

  defp note(pass_id, what, text) do
    run_id = String.replace_suffix(pass_id, @base_suffix, "")

    with {repo_key, issue_id} <- ticket(run_id),
         {:error, reason} <- TicketEvents.record(repo_key, issue_id, "note", %{text: text}, run_id: run_id, idempotency: "unclosed_pass:#{pass_id}:#{what}") do
      Logger.warning("The end of QA pass #{pass_id} could not be noted on its ticket issue_id=#{issue_id}: #{inspect(reason)}. #{text}")
    end
  end

  # The ticket of a run going (its spec) or ended (its record); one of neither is the host's alone to say.
  defp ticket(run_id) do
    case RunStore.get_run_spec(run_id) || RunStore.find_run(run_id) do
      %{ticket: %{repo_key: repo_key, issue_id: issue_id}} -> {repo_key, issue_id}
      %{repo_key: repo_key, issue_id: issue_id} when is_binary(issue_id) -> {repo_key, issue_id}
      _unknown -> Logger.warning("QA pass of unknown run #{run_id}: its end is told on its host alone")
    end
  end
end
