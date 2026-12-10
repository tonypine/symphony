defmodule SymphonyElixirWeb.ObservabilityApiController do
  @moduledoc """
  JSON API for Symphony observability data.
  """

  use Phoenix.Controller, formats: [:json]

  plug(SymphonyElixirWeb.Plugs.TicketKey)

  alias Plug.Conn

  alias SymphonyElixir.{
    ConductorGate,
    Config,
    ErrorSentence,
    History,
    Home,
    Inbox,
    Orchestrator,
    PullRequestPage,
    Quality,
    Shipped,
    StatusDashboard,
    Views
  }

  alias SymphonyElixir.Inbox.FromRecord
  alias SymphonyElixir.Learnings.Feed
  alias SymphonyElixirWeb.{ConditionalJSON, Endpoint, Presenter}

  # The frame is padded to the requested width inside StatusDashboard; cap it.
  @max_terminal_columns 1_000

  # A dev server's health check (`verification.dev_server.health_check_url`) gives each probe
  # 250 ms: this answers once the endpoint serves, and reads nothing.
  @spec health(Conn.t(), map()) :: Conn.t()
  def health(conn, _params), do: json(conn, %{ok: true})

  # What a restart or an update drain waits on: the agent runs, how many of them wait between
  # turns, and whether dispatch is paused. Read from the orchestrator's snapshot alone, so a page
  # presenter that fails `GET /api/v1/state` can't keep the app from installing the release that
  # fixes it (TP-1550).
  @spec drain(Conn.t(), map()) :: Conn.t()
  def drain(conn, _params) do
    case Orchestrator.snapshot(orchestrator(), snapshot_timeout_ms()) do
      %{} = snapshot ->
        running = Map.get(snapshot, :running, [])

        json(conn, %{
          running: length(running),
          between_turns: Enum.count(running, &Presenter.stops_with_symphony?/1),
          # The Conductor turns running, which the stop waits for (`SymphonyElixir.ConductorGate`).
          conductor_runs: ConductorGate.status().running,
          paused: match?(%{paused: true}, Map.get(snapshot, :pause))
        })

      :timeout ->
        error_response(conn, 503, "snapshot_timeout", "Snapshot timed out")

      :unavailable ->
        error_response(conn, 503, "snapshot_unavailable", "Snapshot unavailable")
    end
  end

  @spec state(Conn.t(), map()) :: Conn.t()
  def state(conn, %{"format" => "terminal"} = params) do
    case StatusDashboard.frame(terminal_columns(params), status_dashboard()) do
      {:ok, frame} ->
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(200, frame)

      :unavailable ->
        error_response(conn, 503, "dashboard_unavailable", "Terminal dashboard is unavailable")
    end
  end

  def state(conn, _params) do
    timeout = snapshot_timeout_ms()
    # One read of the config for the whole payload: it asks for the settings once per ticket.
    json(conn, Config.pinned(fn -> Presenter.state_payload(orchestrator(), timeout, stray_processes(), inbox(), setup(), github_updates()) end))
  end

  @spec inbox(Conn.t(), map()) :: Conn.t()
  def inbox(conn, _params) do
    json(conn, Config.pinned(fn -> Presenter.inbox_payload(orchestrator(), snapshot_timeout_ms(), inbox()) end))
  end

  @spec initiatives(Conn.t(), map()) :: Conn.t()
  def initiatives(conn, _params) do
    json(conn, Config.pinned(fn -> Presenter.initiatives_payload(orchestrator(), snapshot_timeout_ms(), initiatives(), inbox()) end))
  end

  @spec dispatch_order(Conn.t(), map()) :: Conn.t()
  def dispatch_order(conn, _params) do
    json(conn, Config.pinned(fn -> Presenter.dispatch_order_payload(orchestrator(), snapshot_timeout_ms()) end))
  end

  # The queue page (`offset`, `limit`) and the saved filter (`view=<id>`, or the inline filters of
  # `GET /api/v1/tickets`) the Home read's queue rows take (`SymphonyElixir.Home.Queue`).
  @spec home(Conn.t(), map()) :: Conn.t()
  def home(conn, params) do
    with {:ok, page} <- Home.Queue.page(params),
         {:ok, done} <- Home.RecentlyDone.page(params),
         {:ok, view, spec} <- Views.from_params(params) do
      query = Map.merge(page, %{done: done, view: view, filters: spec.filters})
      ConditionalJSON.json(conn, Config.pinned(fn -> Presenter.home_payload(orchestrator(), snapshot_timeout_ms(), query) end))
    else
      {:error, :not_found} -> error_response(conn, 404, "view_not_found", "No view has the id #{params["view"]}")
      {:error, {:invalid, message}} -> error_response(conn, 400, "invalid_query", message)
    end
  end

  @spec repos(Conn.t(), map()) :: Conn.t()
  def repos(conn, _params) do
    case Presenter.repos_payload(orchestrator(), snapshot_timeout_ms()) do
      {:ok, payload} ->
        json(conn, payload)

      {:error, reason} ->
        error_response(conn, 503, "config_unavailable", Config.format_error(reason))
    end
  end

  @spec issue(Conn.t(), map()) :: Conn.t()
  def issue(conn, %{"issue_identifier" => issue_identifier}) do
    case Config.pinned(fn -> Presenter.issue_payload(issue_identifier, orchestrator(), snapshot_timeout_ms()) end) do
      {:ok, payload} ->
        ConditionalJSON.json(conn, payload)

      {:error, :issue_not_found} ->
        error_response(conn, 404, "issue_not_found", "Issue not found")
    end
  end

  @spec watch_check(Conn.t(), map()) :: Conn.t()
  def watch_check(conn, %{"issue_identifier" => issue_identifier}) do
    case Presenter.watch_check_payload(issue_identifier, Endpoint.config(:watch_check) || []) do
      {:ok, payload} -> json(conn, payload)
      {:error, :not_watched} -> error_response(conn, 404, "issue_not_watched", "The PR watcher doesn't watch this issue")
      {:error, :watcher_not_running} -> error_response(conn, 503, "watcher_not_running", "The PR watcher of this issue's repo isn't running")
      {:error, reason} -> error_response(conn, 502, "watch_check_failed", ErrorSentence.describe_failure("The PR watcher could not read the pull request.", reason))
    end
  end

  @spec pull_request(Conn.t(), map()) :: Conn.t()
  def pull_request(conn, %{"repo_key" => repo_key, "number" => number}) do
    opts = Keyword.merge([live: &live/0], Endpoint.config(:pull_request_page) || [])

    case PullRequestPage.fetch(repo_key, number, opts) do
      {:ok, payload} -> json(conn, payload)
      {:error, :unknown_repo} -> error_response(conn, 404, "unknown_repo", "Unknown repo")
      {:error, :not_found} -> error_response(conn, 404, "not_found", "Pull request not found")
    end
  end

  # What runs and what waits on the Director now, for the page's `waiting_on`; nothing when the
  # snapshot can't be read.
  defp live do
    case Orchestrator.snapshot(orchestrator(), snapshot_timeout_ms()) do
      %{} = snapshot ->
        %{running: FromRecord.working_ids(snapshot), you: snapshot |> Inbox.items(inbox()) |> MapSet.new(& &1.issue_id)}

      _unavailable ->
        %{running: MapSet.new(), you: MapSet.new()}
    end
  end

  @spec runs(Conn.t(), map()) :: Conn.t()
  def runs(conn, params) do
    case Quality.runs_payload(params) do
      {:ok, payload} ->
        conn
        |> maybe_put_export_header(params)
        |> json(payload)

      {:error, reason} ->
        error_response(conn, 400, "invalid_runs_filter", inspect(reason))
    end
  end

  @spec history(Conn.t(), map()) :: Conn.t()
  def history(conn, params) do
    case History.payload(params) do
      {:ok, payload} -> json(conn, payload)
      {:error, :invalid_days} -> error_response(conn, 400, "invalid_days", "days must be an integer from 1 to 90")
    end
  end

  @spec shipped(Conn.t(), map()) :: Conn.t()
  def shipped(conn, params) do
    case Shipped.payload(params) do
      {:ok, payload} -> json(conn, payload)
      {:error, :invalid_days} -> error_response(conn, 400, "invalid_days", "days must be an integer from 1 to 90")
    end
  end

  @spec learnings(Conn.t(), map()) :: Conn.t()
  def learnings(conn, params), do: json(conn, Feed.payload(params))

  @spec quality_report(Conn.t(), map()) :: Conn.t()
  def quality_report(conn, %{"session_id" => session_id} = params) do
    case Quality.session_report(session_id, params) do
      {:ok, payload} ->
        json(conn, payload)

      {:error, :session_not_found} ->
        error_response(conn, 404, "session_not_found", "Session not found")

      {:error, reason} ->
        error_response(conn, 400, "invalid_runs_filter", inspect(reason))
    end
  end

  @spec transcript(Conn.t(), map()) :: Conn.t()
  def transcript(conn, %{"identifier" => issue_identifier} = params) do
    transcript_result =
      case Map.fetch(params, "repo_key") do
        {:ok, repo_key} ->
          Presenter.transcript_payload(repo_key, issue_identifier, orchestrator(), snapshot_timeout_ms())

        :error ->
          Presenter.transcript_payload(issue_identifier, orchestrator(), snapshot_timeout_ms())
      end

    case transcript_result do
      {:ok, payload} ->
        json(conn, payload)

      {:error, :issue_not_found} ->
        error_response(conn, 404, "transcript_not_found", "Transcript not found")

      {:error, :snapshot_unavailable} ->
        error_response(conn, 503, "snapshot_unavailable", "Snapshot unavailable")
    end
  end

  @spec refresh(Conn.t(), map()) :: Conn.t()
  def refresh(conn, _params) do
    case Presenter.refresh_payload(orchestrator()) do
      {:ok, payload} ->
        conn
        |> put_status(202)
        |> json(payload)

      {:error, :unavailable} ->
        error_response(conn, 503, "orchestrator_unavailable", "Orchestrator is unavailable")
    end
  end

  @spec method_not_allowed(Conn.t(), map()) :: Conn.t()
  def method_not_allowed(conn, _params) do
    error_response(conn, 405, "method_not_allowed", "Method not allowed")
  end

  @spec not_found(Conn.t(), map()) :: Conn.t()
  def not_found(conn, _params) do
    error_response(conn, 404, "not_found", "Route not found")
  end

  defp error_response(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{error: %{code: code, message: message}})
  end

  defp maybe_put_export_header(conn, %{"export" => "json"}) do
    put_resp_header(conn, "content-disposition", ~s(attachment; filename="symphony-quality-runs.json"))
  end

  defp maybe_put_export_header(conn, _params), do: conn

  defp terminal_columns(%{"columns" => columns}) when is_binary(columns) do
    case Integer.parse(columns) do
      {columns, ""} when columns > 0 -> min(columns, @max_terminal_columns)
      _ -> nil
    end
  end

  defp terminal_columns(_params), do: nil

  defp status_dashboard do
    Endpoint.config(:status_dashboard) || StatusDashboard
  end

  defp orchestrator do
    Endpoint.config(:orchestrator) || SymphonyElixir.Orchestrator
  end

  defp stray_processes do
    Endpoint.config(:stray_processes) || SymphonyElixir.StrayProcesses
  end

  defp inbox do
    Endpoint.config(:inbox) || SymphonyElixir.Inbox
  end

  defp setup do
    Endpoint.config(:setup) || SymphonyElixir.Setup
  end

  # The setup's collaborators, as `GET /api/v1/setup` reads them (tests name fakes in the endpoint's config).
  defp github_updates do
    Endpoint.config(:github_updates) || []
  end

  defp initiatives do
    Endpoint.config(:initiatives) || []
  end

  defp snapshot_timeout_ms do
    Endpoint.config(:snapshot_timeout_ms) || 15_000
  end
end
