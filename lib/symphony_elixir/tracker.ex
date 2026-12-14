defmodule SymphonyElixir.Tracker do
  @moduledoc """
  Adapter boundary for issue tracker reads and writes.

  Every call about a ticket addresses the tracker's issue by the id of the ticket's `linear`
  reference (`SymphonyElixir.TicketRecord.linear_id/2`), never by the ticket's own id: a caller
  passes the ticket's id and this boundary turns it into Linear's. A ticket whose record holds no
  `linear` reference, or one created in Symphony whose Linear issue is not created yet
  (`SymphonyElixir.LinearCopy`), has no issue in Linear: a write about it returns as done without calling Linear,
  and a read by id leaves it out. An id no record holds is Linear's own (an issue just created, or
  not filed yet) and passes as it is. What a read answers carries Linear's ids;
  `SymphonyElixir.TicketRecord.ticket_id_for_linear/2` finds the ticket of each.
  """

  alias SymphonyElixir.{Config, Linear.Issue, MachineLabels, TicketRecord}

  @typedoc """
  A workflow state as `SymphonyElixir.StateProvisioning` and the Setup checks read it: its name, the
  team it belongs to (`team_key` is the team's short key, `team_id` its id) and, when the read asks
  for them, its `type` (`unstarted`, `started`, `completed`, `canceled`, …) and its `position` in
  the team's board.
  """
  @type workflow_state :: %{
          required(:id) => String.t() | nil,
          required(:name) => String.t() | nil,
          required(:team_id) => String.t() | nil,
          required(:team_key) => String.t() | nil,
          optional(:type) => String.t() | nil,
          optional(:position) => number() | nil
        }

  @typedoc "What a create of a workflow state answers: the state it created, or why it didn't."
  @type created_state :: {:ok, workflow_state()} | {:error, term()}

  @typedoc """
  A label as provisioning reads it: its name and the team that defines it (`team_key` is the team's
  short key, `team_id` its id; both are nil for a workspace label).
  """
  @type label :: %{
          id: String.t() | nil,
          name: String.t() | nil,
          team_id: String.t() | nil,
          team_key: String.t() | nil
        }

  @typedoc """
  A Linear project a repo route can name: by its id, its slug id or its name. `team_keys` are the
  keys of the teams it belongs to, which `SymphonyElixir.RepoTeams` reads for a project-routed repo.
  """
  @type project :: %{
          id: String.t() | nil,
          name: String.t() | nil,
          slug_id: String.t() | nil,
          team_keys: [String.t()]
        }

  @typedoc """
  An issue `create_issue/1` made: its id, its identifier, its URL and the issue as the create's
  answer describes it. The ticket's record existed before it (`SymphonyElixir.LinearCopy`).
  """
  @type created_issue :: %{id: String.t(), identifier: String.t(), url: String.t() | nil, issue: Issue.t()}

  @typedoc "A Linear team a repo route can name: by its key or its id."
  @type team :: %{id: String.t() | nil, key: String.t() | nil, name: String.t() | nil}

  @typedoc "The workspace's projects and teams, read together for the Setup routing and teams checks."
  @type projects_and_teams :: %{projects: [project()], teams: [team()]}

  @callback fetch_candidate_issues_for_repo(term()) :: {:ok, [term()]} | {:error, term()}
  @callback fetch_issue_by_identifier(String.t()) :: {:ok, Issue.t()} | {:error, term()}
  @callback fetch_issues_by_states_with_failures([String.t()]) ::
              {:ok, [term()], [{String.t(), term()}]} | {:error, term()}
  @callback fetch_issue_states_by_ids([String.t()]) :: {:ok, [term()]} | {:error, term()}
  @callback update_issue_description(String.t(), String.t()) :: :ok | {:error, term()}
  @callback update_issue_title(String.t(), String.t()) :: :ok | {:error, term()}
  @callback create_comment(String.t(), String.t()) :: :ok | {:error, term()}
  @callback update_issue_state(String.t(), String.t()) :: :ok | {:error, term()}
  @callback add_issue_label(String.t(), String.t()) :: :ok | {:error, term()}
  @callback remove_issue_label(String.t(), String.t()) :: :ok | {:error, term()}
  @callback create_comment_with_id(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  @callback create_reply(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  @callback workflow_state_exists?(String.t(), [String.t()]) :: {:ok, boolean()} | {:error, term()}
  @callback workflow_states() :: {:ok, [workflow_state()]} | {:error, term()}
  @callback create_workflow_state(String.t(), String.t(), String.t(), keyword()) :: created_state()
  @callback labels() :: {:ok, [label()]} | {:error, term()}
  @callback team_workflow_states(String.t()) :: {:ok, [workflow_state()]} | {:error, term()}
  @callback team_labels(String.t()) :: {:ok, [label()]} | {:error, term()}
  @callback create_label(String.t(), String.t()) :: {:ok, label()} | {:error, term()}
  @callback projects_and_teams() :: {:ok, projects_and_teams()} | {:error, term()}
  @callback update_issue_priority(String.t(), 0..4) :: :ok | {:error, term()}
  @callback create_issue(map()) :: {:ok, created_issue()} | {:error, term()}
  @callback add_related(String.t(), String.t()) :: :ok | {:error, term()}

  @spec fetch_candidate_issues_for_repo(term()) :: {:ok, [term()]} | {:error, term()}
  def fetch_candidate_issues_for_repo(repo) do
    adapter().fetch_candidate_issues_for_repo(repo)
  end

  @spec fetch_issue_by_identifier(String.t()) :: {:ok, Issue.t()} | {:error, term()}
  def fetch_issue_by_identifier(identifier) when is_binary(identifier) do
    adapter().fetch_issue_by_identifier(identifier)
  end

  @doc """
  The tickets in `states`, with the repos whose read failed as `{repo_name, reason}`, so a caller
  can say its list is partial instead of passing it off as complete.
  """
  @spec fetch_issues_by_states_with_failures([String.t()]) ::
          {:ok, [term()], [{String.t(), term()}]} | {:error, term()}
  def fetch_issues_by_states_with_failures(states) do
    adapter().fetch_issues_by_states_with_failures(states)
  end

  @spec fetch_issue_states_by_ids([String.t()]) :: {:ok, [term()]} | {:error, term()}
  def fetch_issue_states_by_ids(issue_ids) do
    issue_ids
    |> Enum.flat_map(&linear_ids/1)
    |> Enum.uniq()
    |> case do
      [] when issue_ids != [] -> {:ok, []}
      ids -> adapter().fetch_issue_states_by_ids(ids)
    end
  end

  @spec create_comment(String.t(), String.t()) :: :ok | {:error, term()}
  def create_comment(issue_id, body) do
    on_linear(issue_id, :ok, &adapter().create_comment(&1, body))
  end

  @spec update_issue_state(String.t(), String.t()) :: :ok | {:error, term()}
  def update_issue_state(issue_id, state_name) do
    on_linear(issue_id, :ok, &adapter().update_issue_state(&1, state_name))
  end

  @doc """
  Adds the label named `label_name` (matched ignoring case) to the issue. Refuses the
  machine-owned labels (see `SymphonyElixir.MachineLabels`): only the machinery writes those,
  through `set_machine_label/2`.
  """
  @spec add_issue_label(String.t(), String.t()) :: :ok | {:error, term()}
  def add_issue_label(issue_id, label_name) when is_binary(issue_id) and is_binary(label_name) do
    if MachineLabels.owned?(label_name) do
      {:error, :machine_owned_label}
    else
      on_linear(issue_id, :ok, &adapter().add_issue_label(&1, label_name))
    end
  end

  @doc """
  Removes every label named `label_name` (matched ignoring case) from the issue. Refuses the
  machine-owned labels: only the machinery clears those, through `clear_machine_label/2`.
  """
  @spec remove_issue_label(String.t(), String.t()) :: :ok | {:error, term()}
  def remove_issue_label(issue_id, label_name) when is_binary(issue_id) and is_binary(label_name) do
    if MachineLabels.owned?(label_name) do
      {:error, :machine_owned_label}
    else
      on_linear(issue_id, :ok, &adapter().remove_issue_label(&1, label_name))
    end
  end

  @doc """
  Sets a machine-owned label (see `SymphonyElixir.MachineLabels`). This is the only path that may
  write one; a name the machine does not own is refused, so the machinery can't be used to add an
  arbitrary board label.
  """
  @spec set_machine_label(String.t(), String.t()) :: :ok | {:error, term()}
  def set_machine_label(issue_id, label_name) when is_binary(issue_id) and is_binary(label_name) do
    if MachineLabels.owned?(label_name) do
      on_linear(issue_id, :ok, &adapter().add_issue_label(&1, label_name))
    else
      {:error, :not_machine_owned_label}
    end
  end

  @doc "Clears a machine-owned label (see `SymphonyElixir.MachineLabels`); a name it does not own is refused."
  @spec clear_machine_label(String.t(), String.t()) :: :ok | {:error, term()}
  def clear_machine_label(issue_id, label_name) when is_binary(issue_id) and is_binary(label_name) do
    if MachineLabels.owned?(label_name) do
      on_linear(issue_id, :ok, &adapter().remove_issue_label(&1, label_name))
    else
      {:error, :not_machine_owned_label}
    end
  end

  @doc """
  Posts `body` on the issue and answers the id Linear gave the new comment, so a writer that needs
  it later (a reply under it) keeps it from the write rather than reading the comments back. A ticket
  with no `linear` reference has no comment posted: `{:ok, nil}`.
  """
  @spec create_comment_with_id(String.t(), String.t()) :: {:ok, String.t() | nil} | {:error, term()}
  def create_comment_with_id(issue_id, body) when is_binary(issue_id) and is_binary(body),
    do: on_linear(issue_id, {:ok, nil}, &adapter().create_comment_with_id(&1, body))

  @doc "Replaces the issue's description with `description`."
  @spec update_issue_description(String.t(), String.t()) :: :ok | {:error, term()}
  def update_issue_description(issue_id, description) when is_binary(issue_id) and is_binary(description),
    do: on_linear(issue_id, :ok, &adapter().update_issue_description(&1, description))

  @doc "Replaces the issue's title with `title`. A ticket with no `linear` reference has nothing to write."
  @spec update_issue_title(String.t(), String.t()) :: :ok | {:error, term()}
  def update_issue_title(issue_id, title) when is_binary(issue_id) and is_binary(title),
    do: on_linear(issue_id, :ok, &adapter().update_issue_title(&1, title))

  @doc "Posts `body` on the issue as a reply under the comment `parent_comment_id`."
  @spec create_reply(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def create_reply(issue_id, parent_comment_id, body) when is_binary(issue_id) and is_binary(parent_comment_id) and is_binary(body) do
    on_linear(issue_id, :ok, &adapter().create_reply(&1, parent_comment_id, body))
  end

  @doc """
  Whether a workflow state with this name exists in every given team (team keys or
  ids). With no teams, any team having it counts.
  """
  @spec workflow_state_exists?(String.t(), [String.t()]) :: {:ok, boolean()} | {:error, term()}
  def workflow_state_exists?(state_name, teams) when is_binary(state_name) and is_list(teams) do
    adapter().workflow_state_exists?(state_name, teams)
  end

  @doc "Every workflow state the tracker defines, across all teams."
  @spec workflow_states() :: {:ok, [workflow_state()]} | {:error, term()}
  def workflow_states, do: adapter().workflow_states()

  @doc """
  Creates a workflow state named `state_name` with the hex `color` in `team` (a team key or id), and
  returns it: `SymphonyElixir.StateProvisioning` creates a missing phase state, and a confirmed Setup
  fix (`SymphonyElixir.Setup.Fixes`) a missing designed state. `opts`: `:type` (`started` by
  default) and `:position` (left to the tracker when absent or nil).
  """
  @spec create_workflow_state(String.t(), String.t(), String.t(), keyword()) :: created_state()
  def create_workflow_state(state_name, team, color, opts \\ []) when is_binary(state_name) and is_binary(team) and is_binary(color) do
    adapter().create_workflow_state(state_name, team, color, opts)
  end

  @doc "Every label the tracker defines, workspace-wide and per team."
  @spec labels() :: {:ok, [label()]} | {:error, term()}
  def labels, do: adapter().labels()

  @doc "The workflow states of the team `team` (its key), in one request."
  @spec team_workflow_states(String.t()) :: {:ok, [workflow_state()]} | {:error, term()}
  def team_workflow_states(team) when is_binary(team), do: adapter().team_workflow_states(team)

  @doc "The labels the team `team` (its key) can use, its own and the workspace's, in one request."
  @spec team_labels(String.t()) :: {:ok, [label()]} | {:error, term()}
  def team_labels(team) when is_binary(team), do: adapter().team_labels(team)

  @doc "The workspace's projects and teams, in one request."
  @spec projects_and_teams() :: {:ok, projects_and_teams()} | {:error, term()}
  def projects_and_teams, do: adapter().projects_and_teams()

  @doc """
  Creates a label named `label_name` in `team` (a team key or id), and returns it. Used only by
  `SymphonyElixir.StateProvisioning` to create a label that is missing.
  """
  @spec create_label(String.t(), String.t()) :: {:ok, label()} | {:error, term()}
  def create_label(label_name, team) when is_binary(label_name) and is_binary(team) do
    adapter().create_label(label_name, team)
  end

  @doc """
  Sets the priority of the issue `issue_id` (an id) to Linear's number for it: 0 none, 1 urgent,
  2 high, 3 medium, 4 low. The Director's set-priority move (`SymphonyElixir.DirectorPriority`).
  """
  @spec update_issue_priority(String.t(), 0..4) :: :ok | {:error, term()}
  def update_issue_priority(issue_id, priority) when is_binary(issue_id) and priority in 0..4,
    do: on_linear(issue_id, :ok, &adapter().update_issue_priority(&1, priority))

  @doc """
  Creates an issue from `attrs`: `title`, `description`, `priority` (Linear's number), `team` (a key
  or an id), `state` (a state name, `Todo` by default), and optionally `project` (a name, slug id or
  id), `assignee_id`, `parent_id` (the id of the issue it is a sub-issue of) and `id` (the issue's
  id, chosen by the caller). Returns its id, identifier, URL and the new issue
  (`t:created_issue/0`). Its one caller is `SymphonyElixir.LinearCopy`, which creates a ticket's
  Linear issue from the ticket's record: no other code creates a Linear issue.
  """
  @spec create_issue(map()) :: {:ok, created_issue()} | {:error, term()}
  def create_issue(attrs) when is_map(attrs), do: adapter().create_issue(attrs)

  @doc """
  Records that the ticket `related` and the ticket `issue_id` are related: a link that holds neither.
  Each is named by its id, its own identifier or an external key and reaches Linear as its `linear`
  reference's id (`SymphonyElixir.TicketRecord.linear_id/2`); with either side holding no `linear`
  reference, no link is made.
  """
  @spec add_related(String.t(), String.t()) :: :ok | {:error, term()}
  def add_related(related, issue_id) when is_binary(related) and is_binary(issue_id) do
    on_linear(related, :ok, fn linear_related ->
      on_linear(issue_id, :ok, &adapter().add_related(linear_related, &1))
    end)
  end

  # Calls `write` with the Linear id of the ticket `issue_id`, or answers `none` without calling
  # Linear when the ticket holds no `linear` reference.
  defp on_linear(issue_id, _none, write) when not is_binary(issue_id), do: write.(issue_id)

  defp on_linear(issue_id, none, write) do
    case TicketRecord.linear_id(issue_id) do
      {:ok, linear_id} -> write.(linear_id)
      :none -> none
    end
  end

  defp linear_ids(issue_id) when not is_binary(issue_id), do: [issue_id]

  defp linear_ids(issue_id) do
    case TicketRecord.linear_id(issue_id) do
      {:ok, linear_id} -> [linear_id]
      :none -> []
    end
  end

  @doc """
  The module this boundary delegates to. A caller about a ticket is handed `SymphonyElixir.Tracker`
  itself, never this module: the adapter takes Linear's ids and would receive the ticket's own.
  """
  @spec adapter() :: module()
  def adapter do
    case Config.settings!().tracker.kind do
      "memory" -> SymphonyElixir.Tracker.Memory
      _ -> SymphonyElixir.Linear.Adapter
    end
  end
end
