defmodule SymphonyElixir.Infrastructure.DesktopTurns do
  @moduledoc """
  Whose turn it is at a macOS host's desktop, as its reports carry it (`desktop`: the `holder`, or nil, and those `waiting`,
  in order). A turn has a `kind`, the sandbox of the ticket it is for (`SymphonyElixir.RemoteRuns.Places.ticket_sandbox/2`) or the
  GitHub runner of the job (`runner_id`), and the time `since`. `named/1` says which ticket or job each is.
  """

  alias SymphonyElixir.GitHubRunners.Jobs
  alias SymphonyElixir.RemoteRuns.Places
  alias SymphonyElixir.RunStore

  @kinds %{"qa" => "QA", "end_to_end_test" => "End-to-end test", "github_job" => "GitHub job"}
  @name_max 200

  @typedoc "A report's turns: string keys, as they are kept."
  @type turns :: %{String.t() => map() | nil | [map()]}

  @doc "The `desktop` of a report, what is no turn dropped; nil when nothing has the desktop or waits for it."
  @spec read(term()) :: turns() | nil
  def read(%{} = desktop) do
    holder = turn(field(desktop, :holder))
    waiting = for said <- List.wrap(field(desktop, :waiting)), turn = turn(said), do: turn
    if holder || waiting != [], do: %{"holder" => holder, "waiting" => waiting}
  end

  def read(_none), do: nil

  defp turn(%{} = said) do
    kind = field(said, :kind)

    texts = for name <- ~w(sandbox runner_id since)a, text = text(said, name), into: %{}, do: {Atom.to_string(name), text}

    if is_map_key(@kinds, kind), do: Map.put(texts, "kind", kind)
  end

  defp turn(_none), do: nil

  defp text(said, name) do
    case field(said, name) do
      text when is_binary(text) and text != "" -> text
      _none -> nil
    end
  end

  defp field(said, name), do: Map.get(said, name, Map.get(said, Atom.to_string(name)))

  @doc ~S|The turns of a host's last report, each by its `kind`, its `name` ("SY-61 QA", "macos checks (app)") and `since`; nil when there are none.|
  @spec get_named_turns(map() | nil) :: turns() | nil
  def get_named_turns(%{"desktop" => %{"holder" => holder, "waiting" => waiting}}) do
    %{"holder" => holder && with_name(holder), "waiting" => Enum.map(waiting, &with_name/1)}
  end

  def get_named_turns(_last_report), do: nil

  defp with_name(turn), do: %{"kind" => turn["kind"], "name" => String.slice(name(turn), 0, @name_max), "since" => turn["since"]}

  # What Symphony does not know the ticket or the job of goes by its kind.
  defp name(%{"kind" => "github_job"} = turn), do: job_name(turn["runner_id"]) || @kinds["github_job"]

  defp name(%{"kind" => kind} = turn) do
    case ticket(turn["sandbox"]) do
      nil -> @kinds[kind]
      identifier when kind == "qa" -> "#{identifier} QA"
      identifier -> "#{identifier} #{String.downcase(@kinds[kind])}"
    end
  end

  # A runner's name at GitHub is its id here.
  defp job_name(runner_id), do: Enum.find_value(rows(Jobs.list()), &(&1.runner_name == runner_id && &1.name))

  defp ticket(sandbox) do
    Enum.find_value(rows(RunStore.list_run_specs()), fn
      %{ticket: %{repo_key: repo_key, issue_id: issue_id, identifier: identifier}} ->
        Places.ticket_sandbox(repo_key, issue_id) == sandbox && identifier

      _of_no_ticket ->
        nil
    end)
  end

  # The names are for a person to read: a store that can't be read leaves the kinds.
  defp rows(rows) when is_list(rows), do: rows
  defp rows({:error, _reason}), do: []
end
