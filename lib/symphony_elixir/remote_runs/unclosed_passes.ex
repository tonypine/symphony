defmodule SymphonyElixir.RemoteRuns.UnclosedPasses do
  @moduledoc """
  The QA passes a host ended by itself, their runner gone (a run cancelled, a runner that died), whose
  app still runs on it or that no one could check, as the host's reports carry them (`unclosed_passes`:
  `pass_id`, `still_running` and `detail`). The runner that would have said so on the ticket cannot, so
  Symphony does: a note on the ticket of each pass's run, once for what it says, and one when what still
  ran is gone. What still runs holds the host's desktop, so the host's own `status` says it too
  (`held_by/1`), whoever left it and whether its run is known or not.
  """

  require Logger

  alias SymphonyElixir.{RunStore, TicketEvents}

  # The pass of a change's base is its run's, with this added (`SymphonyElixir.Runner.QaSteps`).
  @base_suffix ".qa-base"
  @detail_max 2_000
  @held_by_max 200

  @typedoc "A pass as a report carries it; `pass_id` is nil for what no pass the host knows left."
  @type pass :: %{required(String.t()) => String.t() | boolean() | nil}

  @doc "The `unclosed_passes` of a host's report; what is not a pass is dropped, nil when it has none."
  @spec read(term()) :: [pass()] | nil
  def read(passes) when is_list(passes) do
    read =
      for %{} = pass <- passes, detail = field(pass, :detail), is_binary(detail) and detail != "" do
        pass_id = field(pass, :pass_id)
        pass_id = if is_binary(pass_id) and pass_id != "", do: pass_id
        %{"pass_id" => pass_id, "still_running" => field(pass, :still_running) == true, "detail" => String.slice(detail, 0, @detail_max)}
      end

    if read != [], do: read
  end

  def read(_passes), do: nil

  defp field(pass, name), do: Map.get(pass, name, Map.get(pass, Atom.to_string(name)))

  @doc "What holds the desktop of a host whose last report is `last_report`, on one line; nil when nothing."
  @spec held_by(map() | nil) :: String.t() | nil
  def held_by(%{"unclosed_passes" => passes}) do
    case for(%{"still_running" => true, "detail" => detail} <- passes, uniq: true, do: detail) do
      [] -> nil
      details -> details |> Enum.join("; ") |> String.split("\n", trim: true) |> Enum.join("; ") |> String.slice(0, @held_by_max)
    end
  end

  def held_by(_last_report), do: nil

  @doc """
  Tells the tickets of `host`'s passes what its report says (see the moduledoc), `previous` being the
  report before it. A note that could not be recorded is logged.
  """
  @spec tell(map(), map() | nil) :: :ok
  def tell(%{last_report: last_report} = host, previous) do
    name = Map.get(host, :name) || host.id
    now = by_pass(last_report)

    for {pass_id, %{"still_running" => still_running, "detail" => detail}} <- now do
      if still_running do
        note(pass_id, "left", "An app of this ticket's QA pass still runs on host #{name}, its runner gone: #{detail}. The host's desktop is given to no one until it is gone.")
      else
        note(pass_id, "unchecked", "Whether the app of this ticket's QA pass is closed on host #{name} was not checked, its runner gone: #{detail}")
      end
    end

    for {pass_id, %{"still_running" => true}} <- by_pass(previous), not match?(%{^pass_id => %{"still_running" => true}}, now) do
      note(pass_id, "gone", "The app this ticket's QA pass had left on host #{name} is gone.")
    end

    :ok
  end

  defp by_pass(%{"unclosed_passes" => passes}), do: for(%{"pass_id" => pass_id} = pass <- passes, is_binary(pass_id), into: %{}, do: {pass_id, pass})
  defp by_pass(_last_report), do: %{}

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
