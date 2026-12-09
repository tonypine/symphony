defmodule SymphonyElixir.StateMachine do
  @moduledoc """
  The dispatch half of the ticket state machine (`docs/design/state-machine.md`): the states the
  machine picks work up from.

  There is one machine. The `legacy` version and the per-repo `repositories[].state_machine` switch
  are gone with the `In Review` and `Human Review` states; a config that still sets the key loads
  with a deprecation warning (`SymphonyElixir.Config.SystemSchema`).

  `active_states/1` is the flow's own active states (`flow_active_states/0`), the waiting state and
  the phase states (`code_review`, `qa`, `epic_review`, `ci_fix`), never a retired state
  (`SymphonyElixir.TransitionGuard.retired_states/0`, `Plan Review` among them): no run starts there.
  Which states get runs is the flow's, so no setting lists them.
  """

  alias SymphonyElixir.TransitionGuard

  # The states the flow works a ticket in besides its phases: a new ticket, the claimed one, the work
  # a review sends back and the landing.
  @flow_active_states ["Todo", "In Progress", "Rework", "Merging"]

  # The phase states dispatch picks work up from.
  @phase_fields [:code_review_state, :qa_state, :epic_review_state, :ci_fix_state]

  # The machine's phases in board order: a fixed name or the tracker field that names it. A closed
  # state the order doesn't place goes last, in the order the config lists it.
  @board [
    "Backlog",
    "Todo",
    "In Progress",
    :code_review_state,
    :qa_state,
    "Merging",
    "Rework",
    :epic_review_state,
    :waiting_on_sub_issues_state,
    :ci_fix_state,
    "Done",
    "Canceled",
    "Cancelled"
  ]
  @closed_rank length(@board)

  @typedoc "A phase of the machine: its name as the workflow names it and whether entering it dispatches a run."
  @type phase :: %{name: String.t(), dispatches: boolean()}

  @doc """
  The states the flow works a ticket in besides its phases and the waiting state: `Todo`,
  `In Progress`, `Rework` and `Merging`. Fixed by Symphony, the same for every install.
  """
  @spec flow_active_states() :: [String.t()]
  def flow_active_states, do: @flow_active_states

  @doc """
  The states dispatch picks work up from for `settings`: the flow's active states, the waiting
  state and the phase states, never a retired state.
  """
  @spec active_states(map() | nil) :: [String.t()]
  def active_states(settings) do
    tracker_active_states(field(settings, :tracker) || field(settings, "tracker") || %{}, settings)
  end

  @doc """
  The states dispatch picks work up from for bare tracker settings: the flow's active states, the
  tracker's waiting state and its phase states, never a retired state.
  """
  @spec tracker_active_states(map()) :: [String.t()]
  def tracker_active_states(tracker) when is_map(tracker), do: tracker_active_states(tracker, tracker)

  defp tracker_active_states(tracker, phase_source) do
    waiting = field(tracker, :waiting_on_sub_issues_state) || field(tracker, "waiting_on_sub_issues_state")

    (@flow_active_states ++ [waiting] ++ phase_states(phase_source))
    |> Enum.filter(&present_string?/1)
    |> Enum.uniq_by(&normalize/1)
    |> Enum.reject(&TransitionGuard.retired_state?/1)
  end

  defp normalize(state), do: state |> to_string() |> String.trim() |> String.downcase()

  @doc """
  The configured phase state names dispatch picks work up from, present and non-empty.

  Accepts the runtime settings struct, whose phase states sit under `tracker`, or a bare tracker
  map, whose fields sit at its top level.
  """
  @spec phase_states(map() | nil) :: [String.t()]
  def phase_states(settings) do
    @phase_fields
    |> Enum.map(&phase_state(settings, &1))
    |> Enum.filter(&present_string?/1)
  end

  defp phase_state(settings, field_name) do
    field(settings, field_name) || field(field(settings, :tracker), field_name)
  end

  @doc """
  Every phase of the machine for `settings`, once each and in board order: `Backlog`, the flow's
  active states, the phase states (Code Review, QA, Epic Review, CI Fix), the waiting state
  and the closed states, each by the name the workflow gives it. `dispatches` is true for a phase
  dispatch picks work up from (`active_states/1`), except the waiting state, where a plan parent
  waits on its sub-tickets and no run starts (`SymphonyElixir.SubIssueWait.held?/3`).
  """
  @spec phases(map()) :: [phase()]
  def phases(settings) do
    tracker = field(settings, :tracker)
    waiting = phase_state(settings, :waiting_on_sub_issues_state)
    active = settings |> active_states() |> MapSet.new(&normalize/1)
    closed = tracker |> field(:terminal_states) |> List.wrap()
    named = [waiting | phase_states(settings)]

    (["Backlog" | @flow_active_states] ++ named ++ closed)
    |> Enum.filter(&present_string?/1)
    |> Enum.uniq_by(&normalize/1)
    |> Enum.with_index()
    |> Enum.sort_by(fn {name, index} -> {board_rank(name, settings), index} end)
    |> Enum.map(fn {name, _index} ->
      %{name: name, dispatches: MapSet.member?(active, normalize(name)) and not same?(name, waiting)}
    end)
  end

  defp board_rank(name, settings) do
    Enum.find_index(@board, &same?(name, board_name(&1, settings))) || @closed_rank
  end

  defp board_name(field_name, settings) when is_atom(field_name), do: phase_state(settings, field_name)
  defp board_name(name, _settings), do: name

  defp same?(name, other), do: is_binary(other) and normalize(name) == normalize(other)

  defp field(map, key) when is_map(map), do: Map.get(map, key)
  defp field(_map, _key), do: nil

  defp present_string?(value), do: is_binary(value) and String.trim(value) != ""
end
