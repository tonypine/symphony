defmodule SymphonyElixir.RemoteRuns.MacQueue do
  @moduledoc """
  Who gets a Mac's next free place: tickets' VMs and the job VMs of GitHub's jobs share the two a Mac has
  (`SymphonyElixir.RemoteRuns.Places`), in the order of the dispatch queue. A job stands where the ticket of its branch does
  (`auto/<ticket>`), before that ticket's own next run; a job of no queued ticket, as main's and a release's, stands first.

  Both sides ask before they take the last place: a ticket's placement whether a job that waits for a place stands before it
  (`find_job_before/2`), and a job's whether such a ticket does (`find_ticket_before/2`). Each waits only for one that waits
  for that place itself, as the last look at the jobs (`SymphonyElixir.GitHubRunners.waiting_for_mac/1`) and the last dispatch
  pass (`SymphonyElixir.GitHubRunners.tickets_wait_for_mac/2`) found them, so the first of all of them always goes.
  """

  alias SymphonyElixir.Dispatch.Queue
  alias SymphonyElixir.RunStore

  @typedoc "A job, or a repository's jobs, that wait for a Mac's place: where they stand, and which they are."
  @type waiting_job :: %{place: Queue.place(), repository_id: String.t()}
  @type waiting_ticket :: %{issue_id: String.t(), identifier: String.t()}
  @type facts :: %{places: %{String.t() => Queue.place()}, ids: %{String.t() => String.t()}}

  @doc "The queue as the run store holds it; an empty one when it can't be read: no order is known then."
  @spec read() :: facts()
  def read do
    case RunStore.queue_facts() do
      %{places: places, ids: ids} -> %{places: places, ids: ids}
      {:error, _reason} -> %{places: %{}, ids: %{}}
    end
  end

  @doc "Where a job of `branch` stands."
  @spec get_place_of_branch(String.t() | nil, facts()) :: Queue.place()
  def get_place_of_branch("auto/" <> identifier, facts), do: Map.get(facts.places, facts.ids[identifier], [])
  def get_place_of_branch(_branch, _facts), do: []

  @doc "The first of `jobs` that stands before the ticket `issue_id`'s next run; nil when none does, or the ticket holds no place."
  @spec find_job_before([waiting_job()], String.t()) :: waiting_job() | nil
  def find_job_before([], _issue_id), do: nil

  def find_job_before(jobs, issue_id) do
    place = read().places[issue_id]
    first = Enum.min_by(jobs, & &1.place)
    if place != nil and first.place <= place, do: first
  end

  @doc "The first of `tickets` that stands before `place`, a job's; nil when none does."
  @spec find_ticket_before([waiting_ticket()], Queue.place(), facts()) :: waiting_ticket() | nil
  def find_ticket_before(tickets, place, facts) do
    tickets
    |> Enum.filter(&(is_map_key(facts.places, &1.issue_id) and facts.places[&1.issue_id] < place))
    |> Enum.min_by(&facts.places[&1.issue_id], fn -> nil end)
  end
end
