defmodule SymphonyElixir.PlanBrief do
  @moduledoc """
  A plan's brief on the ticket's record (`plan_brief`, `SymphonyElixir.TicketState`), read once when
  the plan enters `Plan Review` instead of on every read of the Inbox.

  `capture/2` builds what the Inbox shows of a plan from the ticket's record: whether it is a plan
  (label `plan` or `breakdown` on the record) and its sub-tickets in landing order (the record's
  sub-issues, each with the title, URL, phase and filing time its own record holds). The plan's
  open choices are its open Questions (`SymphonyElixir.Questions`), which the Inbox reads from the
  record itself (`SymphonyElixir.Inbox.Item.from_plan_brief/2`), so the capture stores none. The
  one thing only Linear holds is the plan run's latest `## Review brief` comment, which it reads
  from the ticket's comments and parses (`SymphonyElixir.Inbox.ReviewBrief`). It stores them with
  when they were read (`read_at`) and clears `plan_brief_error`; a capture that fails stores
  `plan_brief: nil` and the reason in `plan_brief_error`, which the reconciler reads to try again
  (`retry_failed/2`).

  Two things capture it, each in a task of its own bounded in time (`capture_async/2`): a move of
  Symphony's into `Plan Review` (`SymphonyElixir.TicketSignals.record_phase/3`), which a plan
  revision makes again, and the reconciler, for a capture that failed. The capture runs only where the application
  env's `:plan_brief_capture` is not false (tests turn it off) and over a Linear tracker. The
  application env's `:plan_brief_opts` gives every entry point its default options (a test's Linear
  client and settings); the options a caller passes win.
  """

  require Logger

  alias SymphonyElixir.{Config, PlanReview, RunStore, TicketRecord, TicketState}
  alias SymphonyElixir.HumanActions.Collector
  alias SymphonyElixir.Inbox.ReviewBrief
  alias SymphonyElixir.Linear.{Client, Issue, Usage}
  alias SymphonyElixir.Tracker.Memory
  alias SymphonyElixirWeb.ObservabilityPubSub

  @timeout_ms 15_000
  @comment_last 30

  # Only the review brief comment is read from Linear: everything else of the plan is on the record.
  @query """
  query SymphonyPlanBrief($id: String!, $commentLast: Int!) {
    issue(id: $id) {
      id
      comments(last: $commentLast, orderBy: createdAt) {
        nodes { id body createdAt }
        pageInfo { hasPreviousPage startCursor }
      }
    }
  }
  """

  @typedoc "A sub-ticket of the plan as its record holds it."
  @type sub_ticket :: %{
          identifier: String.t() | nil,
          title: String.t() | nil,
          url: String.t() | nil,
          state: String.t() | nil
        }

  @typedoc """
  The plan's brief: the review brief parsed (`ReviewBrief.parse/1`, nil when the plan has none), its
  sub-tickets in landing order, its choices (none: a plan's open choices are the Questions on its
  record) and when they were read.
  """
  @type t :: %{
          brief: ReviewBrief.parsed() | ReviewBrief.raw() | nil,
          sub_tickets: [sub_ticket()],
          choices: [map()],
          read_at: DateTime.t() | nil
        }

  @typedoc "The ticket a capture is for: its repo key and Linear issue id."
  @type ticket :: {String.t(), String.t()}

  @doc """
  Builds the plan of `ticket` from its record, with its review brief read from Linear, and stores it
  on the record (see the moduledoc). Returns the brief stored, `:skipped` when the repo's tracker is
  neither Linear nor a memory tracker with an issues file, which is read in Linear's place (nothing
  is written), or the reason the capture failed, which the record keeps in `plan_brief_error`.

  `opts`: `:linear_client` (`(query, variables, opts) -> {:ok, body} | {:error, reason}`, default
  `SymphonyElixir.Linear.Client.graphql/3`), `:settings` (the repo's, default
  `Config.settings_for_repo/1`) and `:now`.
  """
  @spec capture(ticket(), keyword()) :: {:ok, t()} | :skipped | {:error, term()}
  def capture({repo_key, issue_id}, opts \\ []) when is_binary(repo_key) and is_binary(issue_id) do
    opts = defaults(opts)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    case settings(repo_key, opts) do
      {:ok, %{tracker: %{kind: "linear"}}} ->
        store(repo_key, issue_id, plan(issue_id, fn -> read(issue_id, opts) end, now))

      # A memory tracker's issues file is a fake Linear (a QA server's seed): its issue is read there.
      {:ok, %{tracker: %{kind: "memory", memory_issues_file: path}}} when is_binary(path) ->
        store(repo_key, issue_id, plan(issue_id, fn -> memory_node(repo_key, issue_id) end, now))

      {:ok, _settings} ->
        :skipped

      {:error, reason} ->
        store(repo_key, issue_id, {:error, {:settings, reason}})
    end
  end

  @doc """
  Runs `capture/2` in a task under `:task_supervisor` (default `SymphonyElixir.TaskSupervisor`),
  bounded by `:timeout_ms` (default 15 seconds): a capture that takes longer, or crashes, is stored as
  failed for the reconciler to try again. Returns the task's pid, or `:off` when the application env
  turns the capture off; a task that can't start is logged and returns `:error`. `opts` are also
  those of `capture/2`.
  """
  @spec capture_async(ticket(), keyword()) :: {:ok, pid()} | :off | :error
  def capture_async({repo_key, issue_id} = ticket, opts \\ []) when is_binary(repo_key) and is_binary(issue_id) do
    if enabled?() do
      opts = defaults(opts)
      supervisor = Keyword.get(opts, :task_supervisor, SymphonyElixir.TaskSupervisor)
      {:ok, _pid} = Task.Supervisor.start_child(supervisor, fn -> bounded(ticket, supervisor, opts) end)
    else
      :off
    end
  catch
    kind, reason ->
      Logger.warning("Plan brief: the capture did not start issue_id=#{issue_id}: #{inspect({kind, reason})}")
      :error
  end

  @doc """
  Starts a capture (`capture_async/2`) when `phase`, the phase a move of Symphony's just wrote on
  `repo_key`'s `issue_id`, is the repo's `Plan Review` state; anything else is `:ok` and nothing runs.
  """
  @spec entered(String.t(), String.t(), String.t() | nil, keyword()) :: :ok
  def entered(repo_key, issue_id, phase, opts \\ []) do
    opts = defaults(opts)

    if plan_review?(repo_key, phase, opts), do: capture_async({repo_key, issue_id}, opts)
    :ok
  end

  @doc """
  Captures again, one after the other, each of `records` (the repo's normalized records) whose last
  capture failed (`plan_brief_error`) and which still sits in `repo_key`'s `Plan Review`. Returns how
  many it tried. `opts` are those of `capture/2`.
  """
  @spec retry_failed(String.t(), [map()], keyword()) :: non_neg_integer()
  def retry_failed(repo_key, records, opts) do
    opts = defaults(opts)

    if enabled?() do
      for %{plan_brief_error: error, issue_id: issue_id, phase: phase} <- records,
          is_binary(error),
          plan_review?(repo_key, phase, opts),
          reduce: 0 do
        tried ->
          capture({repo_key, issue_id}, opts)
          tried + 1
      end
    else
      0
    end
  end

  @doc "The plan's brief a record holds (`TicketState`'s `plan_brief`), nil when it holds none."
  @spec from_record(map() | nil) :: t() | nil
  def from_record(%{plan_brief: brief}), do: normalize(brief)
  def from_record(_record), do: nil

  @doc "A stored brief in the shape `t:t/0` gives, so a record read from the store reads the same; nil for anything else."
  @spec normalize(term()) :: t() | nil
  def normalize(%{} = brief) do
    %{
      brief: map_or_nil(Map.get(brief, :brief)),
      sub_tickets: brief |> Map.get(:sub_tickets) |> list_of_maps(),
      choices: brief |> Map.get(:choices) |> list_of_maps(),
      read_at: datetime(Map.get(brief, :read_at))
    }
  end

  def normalize(_brief), do: nil

  defp enabled?, do: Application.get_env(:symphony_elixir, :plan_brief_capture, true) != false

  defp defaults(opts), do: Keyword.merge(Application.get_env(:symphony_elixir, :plan_brief_opts, []), opts)

  defp bounded({repo_key, issue_id} = ticket, supervisor, opts) do
    Usage.put_caller(:plan_brief)
    task = Task.Supervisor.async_nolink(supervisor, fn -> capture(ticket, opts) end)

    case Task.yield(task, Keyword.get(opts, :timeout_ms, @timeout_ms)) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> store(repo_key, issue_id, {:error, {:exit, reason}})
      nil -> store(repo_key, issue_id, {:error, :timeout})
    end
  end

  # Linear is read by the ticket's `linear` reference; a ticket with none has no issue to read.
  defp read(issue_id, opts) do
    case TicketRecord.linear_id(issue_id) do
      {:ok, linear_id} -> read(issue_id, linear_id, opts)
      :none -> {:error, :no_linear_reference}
    end
  end

  defp read(issue_id, linear_id, opts) do
    client = Keyword.get(opts, :linear_client, &Client.graphql/3)

    variables = %{id: linear_id, commentLast: @comment_last}

    # Its audit entry names the ticket whose brief it reads (`SymphonyElixir.Linear.Audit`).
    case Usage.with_context(%{issue_id: issue_id}, fn -> client.(@query, variables, []) end) do
      {:ok, %{"data" => %{"issue" => %{} = node}}} -> read_more(node, client)
      {:ok, %{"data" => %{"issue" => nil}}} -> {:error, :issue_not_found}
      {:ok, body} -> {:error, {:unexpected_response, body}}
      {:error, _reason} = error -> error
    end
  end

  defp memory_node(repo_key, issue_id) do
    case Enum.find(Memory.issue_nodes(%{name: repo_key}), &(&1["id"] == issue_id)) do
      %{} = node -> {:ok, node}
      nil -> {:error, :issue_not_found}
    end
  end

  defp read_more(node, client) do
    with {:ok, [node]} <- Collector.read_more_pages([node], client), do: {:ok, node}
  end

  # A plan is a ticket whose record carries the label `plan` or `breakdown`; its review brief is the
  # one thing `read_node` reads, from Linear.
  defp plan(issue_id, read_node, now) do
    record = ticket_record(issue_id)

    if Enum.any?(record.labels, &Issue.breakdown_label?/1) do
      with {:ok, node} <- read_node.(),
           do: {:ok, %{brief: brief(node), sub_tickets: sub_tickets(record), choices: [], read_at: now}}
    else
      {:error, :not_a_plan}
    end
  end

  # A store error reads as no record: `TicketState.normalize/1` turns it into an empty one.
  defp ticket_record(issue_id), do: TicketState.normalize(RunStore.get_ticket_state(issue_id))

  # The latest `## Review brief` comment, parsed.
  defp brief(node) do
    node
    |> get_in(["comments", "nodes"])
    |> List.wrap()
    |> Enum.filter(&ReviewBrief.brief?(&1["body"]))
    |> Enum.max_by(&(&1["createdAt"] || ""), fn -> nil end)
    |> case do
      %{"body" => body} -> ReviewBrief.parse(body)
      nil -> nil
    end
  end

  # Plans file their sub-tickets in landing order: each sub-issue of the record, as its own record
  # holds it, in the order they were filed; one Symphony keeps no record of comes last.
  defp sub_tickets(record) do
    record.sub_issues
    |> Enum.map(fn link -> {link, ticket_record(link.id)} end)
    |> Enum.sort_by(fn {_link, sub} -> filed_at(sub) end)
    |> Enum.map(fn {link, sub} ->
      %{identifier: sub.issue_identifier || link.identifier, title: sub.title, url: sub.url, state: sub.phase || link.state}
    end)
  end

  defp filed_at(%{created_at: %DateTime{} = at}), do: {0, DateTime.to_unix(at, :microsecond)}
  defp filed_at(_sub), do: {1, 0}

  defp store(repo_key, issue_id, {:ok, brief}) do
    case write(repo_key, issue_id, %{plan_brief: brief, plan_brief_error: nil}) do
      :ok -> {:ok, brief}
      error -> error
    end
  end

  defp store(repo_key, issue_id, {:error, reason} = error) do
    Logger.warning("Plan brief: the capture failed issue_id=#{issue_id}: #{inspect(reason)}")
    with :ok <- write(repo_key, issue_id, %{plan_brief: nil, plan_brief_error: inspect(reason)}), do: error
  end

  defp write(repo_key, issue_id, attrs) do
    case RunStore.update_ticket_state(issue_id, attrs) do
      :ok ->
        ObservabilityPubSub.broadcast_ticket_record_changed(repo_key, issue_id, [:plan_brief])

      {:error, reason} ->
        Logger.warning("Plan brief: the record could not be written issue_id=#{issue_id}: #{inspect(reason)}")
        {:error, {:store, reason}}
    end
  end

  defp plan_review?(repo_key, phase, opts) when is_binary(phase) do
    case settings(repo_key, opts) do
      {:ok, settings} -> PlanReview.in_state?(phase, settings)
      {:error, _reason} -> false
    end
  end

  defp plan_review?(_repo_key, _phase, _opts), do: false

  defp settings(repo_key, opts) do
    case Keyword.fetch(opts, :settings) do
      {:ok, settings} -> {:ok, settings}
      :error -> Config.settings_for_repo(repo_key)
    end
  end

  defp map_or_nil(%{} = map), do: map
  defp map_or_nil(_value), do: nil

  defp list_of_maps(list) when is_list(list), do: Enum.filter(list, &is_map/1)
  defp list_of_maps(_list), do: []

  defp datetime(%DateTime{} = at), do: at
  defp datetime(_at), do: nil
end
