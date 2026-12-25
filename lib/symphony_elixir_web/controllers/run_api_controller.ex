defmodule SymphonyElixirWeb.RunApiController do
  @moduledoc """
  The Run API: what a runner in a remote sandbox calls, authenticated by its run token
  (`SymphonyElixirWeb.Plugs.RunCredential`) and reached over the tailnet like the agent channel.

      POST /run-api/:run_id/reports  {protocol, reports: [{seq, type, payload, artifact?, artifact_meta?, head_sha?}]}
                                         -> {"applied_through"}
      POST /run-api/:run_id/questions {step_id, title, question, why, if_unanswered, recommendation_reason, options}
                                         -> {"question_id", "answer"}
      POST /run-api/:run_id/tools/:name  the MCP arguments -> the MCP result {content, isError}, or 202 {"call_id"}
      GET  /run-api/:run_id/tool_calls/:call_id  -> the MCP result, or 202 {"call_id"} again
      GET  /run-api/:run_id/unproved_checks  -> {"unproved_checks", "refused_checks_answer", "proof_claims", "waiver_requests", "plan_version"}
      POST /run-api/:run_id/waiver_answers {check_ids} -> {"refused", "unanswered"}, or 202 {"call_id"}
      PUT  /run-api/:run_id/saved_work/:piece  the piece's bytes, `x-sha256` -> {"kept": true}
      GET  /run-api/:run_id/saved_work/:piece  -> the bytes of the piece of the saved work the run's spec puts back
      PUT  /run-api/:run_id/gallery_base_pictures/:key/:piece  a piece of a tar of pictures, from 1, `x-sha256` -> {"received": true}
      POST /run-api/:run_id/gallery_base_pictures/:key  {pieces, sha256}, how many and the whole tar's -> {"kept": true}
      GET  /run-api/:run_id/gallery_base_pictures/:key  -> the tar kept under the key
      GET  /run-api/:run_id/ticket_files/:sha256  -> the bytes of a file attached to the run's ticket

  Ticket files (`SymphonyElixir.TicketFiles`): `404` for a file the run's spec does not name
  (`ticket_files`), or whose bytes Symphony no longer holds.

  Saved work (`SymphonyElixir.RemoteRuns.SavedWork`): a piece is `404` for a run with no ticket, or, read, one the spec does
  not put back; `422` for a name that is no piece, or a body whose SHA-256 is not `x-sha256`; `413` over 4 GB.

  The pictures of a base's Gallery (`SymphonyElixir.RemoteRuns.GalleryBasePictures`), for a QA run alone (`403` for
  another): read, `404` when none are kept under the key and `410` when the ones kept were damaged, which removes them;
  written, `422` for a key or a piece that is none, a piece whose SHA-256 is not `x-sha256`, or a whole that misses a
  piece or whose SHA-256 is not the one named; `413` for a piece over
  `SymphonyElixir.RemoteRuns.TransferLimits.body_max_bytes/0`, or pieces over
  `SymphonyElixir.RemoteRuns.GalleryBasePictures.max_bytes/0` together.

  The reports are applied in order by `SymphonyElixir.RemoteRuns.Report`; `applied_through` is the
  last `seq` applied in a row, which the runner resends from. A `protocol` other than this
  engine's or the one before it (`SymphonyElixir.RemoteRuns.RunSpec.accepted_protocols/0`) is `426`.
  A refusal is `{"error": {"code", "message"}}`: `401` for a token that does not open the run (the
  plug), `404` for a run Symphony has no record of, `422` for a malformed body or any invalid report
  (`error.reports` names each one's `seq` and reasons; nothing of the batch is applied) and `503`
  when storage failed (what was applied stays; `error.applied_through` is where to resend from). The router keeps
  Phoenix from logging the parameters (`log: false`): reports carry output.

  A question goes through the one decision path (`SymphonyElixir.RemoteRuns.RunQuestions`):
  `answer` is null while it is open, and the Director's answer (`text`, `option`, `label`) once the
  run asks again a question it answered; `422`
  (`invalid_question`) for a body of the wrong shape or one the writing standard refuses, with the
  standard's message, `404` for a run Symphony has no spec of and `503` when it could not be stored.
  A forwarded tool (`SymphonyElixir.RemoteRuns.ForwardedTools`) answers `200` with its MCP result,
  a refusal of the tool's own included (`isError`); `404` (`not_forwarded`) for a tool the runner
  answers itself or no tool at all, `404` (`not_found`) for a run with no spec and `422`
  (`invalid_arguments`) for a body that is not a JSON object. A runner that sends
  `Symphony-Tool-Calls: continue` is never kept waiting past
  `SymphonyElixir.RemoteRuns.TransferLimits.response_wait_ms/0` (under Cloudflare's 100 s): a call
  still running then answers `202` with its `call_id` (`SymphonyElixir.RemoteRuns.ToolCalls`), and
  `GET tool_calls/:call_id` waits for it as long again; `404` (`unknown_call`) for a call this run
  didn't make or whose result was dropped 10 minutes after it was ready. A call carries a key of its
  runner's (`Symphony-Tool-Call-Key`): sent again with it, as after a restart of Symphony, it is the
  same call and never runs twice (`SymphonyElixir.RemoteRuns.ForwardedTools`).

  The open checks are read now from the ticket's ledger, as the plan's checks step reads them on the
  Mac (`SymphonyElixir.PhaseSteps.LocalSink`), with what a refusal of them would answer
  (`SymphonyElixir.ChecksHold.refusal_answer/3`, `retry` or `ask`): the spec's copy is as old as
  the dispatch. `proof_claims` are the proved checks whose proof the step judges before the handoff
  (`SymphonyElixir.TicketJourney.proof_claims/1`), and `waiver_requests` the checks the
  run asked the Conductor to waive (`check_id`), with its words once it refused (`refusal`:
  `SymphonyElixir.WaiverRequests.list/2`). `404` for a run Symphony has no spec of.

  `waiver_answers` waits for the Conductor's answers to the run's requests to waive `check_ids`
  (`SymphonyElixir.WaiverRequests.await_answers/3`): `refused` holds each check it did not waive with
  its words, `unanswered` the ones no Conductor can answer. It is waited for as a forwarded tool's
  call is (`202`, then `GET tool_calls/:call_id`); a runner whose call Symphony no longer knows, after
  a restart, sends it again. `409` (`run_ended`) once the run ended.
  """

  use Phoenix.Controller, formats: [:json]

  require Logger

  alias Plug.Conn
  alias SymphonyElixir.AgentTools.{FailureAnswer, ToolCrash}
  alias SymphonyElixir.{Artifacts, ChecksHold, PathUnlock, RunStore, WaiverRequests}
  alias SymphonyElixir.PhaseSteps.LocalSink
  alias SymphonyElixir.RemoteRuns.{ForwardedTools, GalleryBasePictures, Report, RunQuestions, RunSpec, TicketContext}
  alias SymphonyElixir.RemoteRuns.{SavedWork, ToolCalls, TransferLimits}

  @spec reports(Conn.t(), map()) :: Conn.t()
  def reports(conn, %{"protocol" => protocol, "reports" => reports}) when is_integer(protocol) and is_list(reports) do
    cond do
      protocol not in RunSpec.accepted_protocols() -> refuse(conn, 426, "upgrade_required", "Run API protocol #{RunSpec.protocol()} is required")
      not Enum.all?(reports, &report?/1) -> refuse(conn, 422, "invalid_reports", "Every report needs an integer seq of 1 or more, a type and a payload object")
      true -> apply_reports(conn, reports)
    end
  end

  def reports(conn, _params), do: refuse(conn, 422, "invalid_reports", "A body of protocol and reports is required")

  defp apply_reports(conn, reports) do
    case Report.apply(conn.assigns.run_id, reports) do
      {:ok, applied_through} -> json(conn, %{applied_through: applied_through})
      {:error, :unknown_run} -> refuse(conn, 404, "not_found", "No such run")
      {:error, {:invalid, problems}} -> refuse(conn, 422, "invalid_reports", "Nothing was applied", reports: problems)
      {:error, {:unavailable, applied_through}} -> refuse(conn, 503, "unavailable", "Resend from applied_through", applied_through: applied_through)
    end
  end

  @spec questions(Conn.t(), map()) :: Conn.t()
  def questions(conn, _params) do
    case RunQuestions.ask(conn.assigns.run_id, conn.body_params) do
      {:ok, %{id: question_id, answer: answer}} -> json(conn, %{question_id: question_id, answer: answer})
      {:error, :unknown_run} -> refuse(conn, 404, "not_found", "No such run")
      {:error, {:invalid, message}} -> refuse(conn, 422, "invalid_question", message)
      {:error, _reason} -> refuse(conn, 503, "unavailable", "The question could not be stored; ask again")
    end
  end

  # The body is the MCP arguments, a JSON object; any other JSON comes wrapped in `_json`.
  @spec tools(Conn.t(), map()) :: Conn.t()
  def tools(conn, %{"name" => name}) do
    arguments = if Map.has_key?(conn.body_params, "_json"), do: :not_an_object, else: conn.body_params

    run_id = conn.assigns.run_id
    key = call_key(conn)
    call = fn -> ForwardedTools.call(run_id, name, arguments, call_key: key) end

    if get_req_header(conn, "symphony-tool-calls") == ["continue"],
      do: tool_answer(conn, ToolCalls.run(run_id, call, TransferLimits.response_wait_ms(), ToolCalls, key), name),
      else: tool_answer(conn, {:ok, call.()}, name)
  end

  # The key the runner made for the call, the same when it sends it again; anything else is none.
  defp call_key(conn) do
    with [key] <- get_req_header(conn, "symphony-tool-call-key"), true <- key =~ ~r/\A[A-Za-z0-9_-]{16,64}\z/, do: key, else: (_none -> nil)
  end

  @spec tool_call(Conn.t(), map()) :: Conn.t()
  def tool_call(conn, %{"call_id" => call_id}), do: tool_answer(conn, ToolCalls.await(conn.assigns.run_id, call_id, TransferLimits.response_wait_ms()), nil)

  defp tool_answer(conn, {:ok, {:ok, result}}, _name), do: json(conn, result)
  defp tool_answer(conn, {:ok, {:error, :not_forwarded}}, name), do: refuse(conn, 404, "not_forwarded", "#{name} is not a tool Symphony answers for a run")
  defp tool_answer(conn, {:ok, {:error, :unknown_run}}, _name), do: refuse(conn, 404, "not_found", "No such run")
  defp tool_answer(conn, {:ok, {:error, :invalid_arguments}}, _name), do: refuse(conn, 422, "invalid_arguments", "The body must be the tool's arguments as a JSON object")

  defp tool_answer(conn, {:ok, {:error, {:crashed, reason}}}, name) do
    %{"code" => code, "message" => message, "reference" => reference} = FailureAnswer.crashed(name || "the tool")
    Logger.error("run_api.tool_call_crashed run_id=#{conn.assigns.run_id} tool=#{name} reference=#{reference} reason=#{Exception.format_exit(reason)}")
    record_crash(conn.assigns.run_id, name, reference, Exception.format_exit(reason))
    refuse(conn, 500, code, message)
  end

  defp tool_answer(conn, {:ok, {:error, :run_ended}}, _name), do: refuse(conn, 409, "run_ended", "The run has ended")
  defp tool_answer(conn, {:ok, {:error, _unread}}, _name), do: refuse(conn, 503, "unavailable", "The ticket's history could not be read; ask again")
  defp tool_answer(conn, {:pending, call_id}, _name), do: conn |> put_status(202) |> json(%{call_id: call_id})
  defp tool_answer(conn, :unknown, _name), do: refuse(conn, 404, "unknown_call", "No such tool call of this run")

  defp record_crash(run_id, name, reference, error) do
    with {:ok, %{ticket: %{issue_id: issue_id, repo_key: repo_key}}} <- RunSpec.stored(run_id),
         do: ToolCrash.record(%{issue_id: issue_id, repo_key: repo_key, run_id: run_id}, name, reference, error)
  end

  @spec unproved_checks(Conn.t(), map()) :: Conn.t()
  def unproved_checks(conn, _params) do
    run_id = conn.assigns.run_id

    case RunSpec.stored(run_id) do
      {:ok, %{ticket: ticket} = spec} ->
        events = with {:error, _reason} <- RunStore.list_ticket_events(ticket.issue_id, []), do: []
        # Read before the checks, so a version written in between is never named for them.
        version = LocalSink.plan_version(%{issue_id: ticket.issue_id})
        checks = LocalSink.unproved_checks(%{issue_id: ticket.issue_id})
        answer = ChecksHold.refusal_answer(events, run_id, to_string(spec.kind))
        claims = TicketContext.encode_checks(LocalSink.proof_claims(%{issue_id: ticket.issue_id}))
        open = TicketContext.encode_checks(checks)
        requests = for request <- WaiverRequests.list(events, run_id), do: Map.take(request, [:check_id, :refusal])
        answered = %{unproved_checks: open, refused_checks_answer: answer, proof_claims: claims}
        json(conn, Map.merge(answered, %{waiver_requests: requests, plan_version: version}))

      {:error, :unknown_run} ->
        refuse(conn, 404, "not_found", "No such run")
    end
  end

  @doc "Waits for the Conductor's answers to the run's requests to waive the checks `check_ids`."
  @spec waiver_answers(Conn.t(), map()) :: Conn.t()
  def waiver_answers(conn, %{"check_ids" => [_ | _] = check_ids}) do
    run_id = conn.assigns.run_id

    case RunSpec.stored(run_id) do
      {:ok, %{ticket: ticket}} ->
        call = fn -> WaiverRequests.await_answers(ticket.issue_id, run_id, check_ids) end
        tool_answer(conn, ToolCalls.run(run_id, call, TransferLimits.response_wait_ms()), nil)

      {:error, :unknown_run} ->
        refuse(conn, 404, "not_found", "No such run")
    end
  end

  def waiver_answers(conn, _params), do: refuse(conn, 422, "invalid_check_ids", "A list of check_ids is required")

  @doc """
  The ticket's grants of protected paths now (`SymphonyElixir.PathUnlock.for_run/2`), which the
  runner reads as each agent turn starts: a grant any decision made since the run started reaches
  the run's next session and prompt.
  """
  @spec path_unlocks(Conn.t(), map()) :: Conn.t()
  def path_unlocks(conn, _params) do
    run_id = conn.assigns.run_id

    case RunSpec.stored(run_id) do
      {:ok, %{ticket: ticket}} -> json(conn, %{path_unlocks: PathUnlock.for_run(ticket, run_id)})
      {:error, :unknown_run} -> refuse(conn, 404, "not_found", "No such run")
    end
  end

  @doc "Keeps a piece of the run's saved work, read from the body into a file, once its SHA-256 is the `x-sha256` sent."
  @spec put_saved_work(Conn.t(), map()) :: Conn.t()
  def put_saved_work(conn, %{"piece" => piece}) do
    received = SavedWork.receiving_file()

    with {:ok, conn} <- receive_body(conn, received, saved_piece_max_bytes(), 0),
         :ok <- SavedWork.put_piece(conn.assigns.run_id, piece, received, conn |> get_req_header("x-sha256") |> List.first("")) do
      json(conn, %{kept: true})
    else
      {:too_large, conn} ->
        File.rm(received)
        refuse(conn, 413, "too_large", "A piece of saved work is at most #{saved_piece_max_bytes()} bytes")

      {failed, reason, conn} ->
        refuse_unreceived(conn, received, "The piece", {failed, reason})

      {:error, :save_too_large} ->
        refuse(conn, 413, "too_large", "A run's saved work is at most #{SavedWork.max_bytes()} bytes")

      {:error, :unknown_run} ->
        refuse(conn, 404, "not_found", "No such run")

      {:error, :unknown_piece} ->
        refuse(conn, 422, "unknown_piece", "#{piece} is no piece of saved work")

      {:error, :sha256_differs} ->
        refuse(conn, 422, "sha256_differs", "The body's SHA-256 is not x-sha256")
    end
  end

  defp refuse_unreceived(conn, received, what, failure) do
    File.rm(received)

    case failure do
      {:unread, reason} -> refuse(conn, 400, "body_unread", "#{what} could not be read whole: #{inspect(reason)}")
      {:unwritten, reason} -> refuse(conn, 500, "unwritten", "#{what} could not be written: #{:file.format_error(reason)}")
    end
  end

  # The body, `max_bytes` at most, into `file`.
  defp receive_body(conn, file, max_bytes, size) do
    case Conn.read_body(conn, length: 8_388_608) do
      {:error, reason} ->
        {:unread, reason, conn}

      {status, data, conn} ->
        size = size + byte_size(data)
        if size > max_bytes, do: {:too_large, conn}, else: receive_more(status, conn, {file, max_bytes}, data, size)
    end
  end

  # 4 GB; a test sets less.
  defp saved_piece_max_bytes, do: Application.get_env(:symphony_elixir, :saved_piece_max_bytes, 4 * 1_073_741_824)

  defp receive_more(status, conn, {file, max_bytes}, data, size) do
    case File.write(file, data, [:append]) do
      :ok when status == :more -> receive_body(conn, file, max_bytes, size)
      :ok -> {:ok, conn}
      {:error, reason} -> {:unwritten, reason, conn}
    end
  end

  @doc "Sends a piece of the saved work the run's spec puts back."
  @spec get_saved_work(Conn.t(), map()) :: Conn.t()
  def get_saved_work(conn, %{"piece" => piece}) do
    case SavedWork.piece_path(conn.assigns.run_id, piece) do
      {:ok, path} -> conn |> put_resp_content_type("application/octet-stream") |> send_file(200, path)
      {:error, :unknown_piece} -> refuse(conn, 422, "unknown_piece", "#{piece} is no piece of saved work")
      {:error, _none} -> refuse(conn, 404, "not_found", "The run puts back no such piece")
    end
  end

  @doc "Receives a piece of the pictures of a base's Gallery a QA run drew, read from the body into a file."
  @spec put_gallery_base_piece(Conn.t(), map()) :: Conn.t()
  def put_gallery_base_piece(conn, %{"key" => key, "piece" => piece}) do
    received = GalleryBasePictures.receiving_file()
    sha256 = conn |> get_req_header("x-sha256") |> List.first("")

    with {:ok, conn} <- receive_body(conn, received, TransferLimits.body_max_bytes(), 0),
         :ok <- GalleryBasePictures.put_piece(conn.assigns.run_id, key, piece, received, sha256) do
      json(conn, %{received: true})
    else
      {:too_large, conn} ->
        File.rm(received)
        refuse(conn, 413, "too_large", "A piece of the pictures of a base's Gallery is at most #{TransferLimits.body_max_bytes()} bytes")

      {:error, reason} ->
        refuse_pictures(conn, reason)

      {failed, reason, conn} ->
        refuse_unreceived(conn, received, "The pictures", {failed, reason})
    end
  end

  @doc "Keeps the pieces a QA run sent as the pictures of a base's Gallery, under the run's key for them."
  @spec keep_gallery_base_pictures(Conn.t(), map()) :: Conn.t()
  def keep_gallery_base_pictures(conn, %{"key" => key} = params) do
    case GalleryBasePictures.keep(conn.assigns.run_id, key, params["pieces"], params["sha256"] || "") do
      :ok -> json(conn, %{kept: true})
      {:error, reason} -> refuse_pictures(conn, reason)
    end
  end

  @doc "Sends the pictures of a base's Gallery kept under a QA run's key for them."
  @spec get_gallery_base_pictures(Conn.t(), map()) :: Conn.t()
  def get_gallery_base_pictures(conn, %{"key" => key}) do
    case GalleryBasePictures.fetch_path(conn.assigns.run_id, key) do
      {:ok, path} -> conn |> put_resp_content_type("application/octet-stream") |> send_file(200, path)
      {:error, reason} -> refuse_pictures(conn, reason)
    end
  end

  defp refuse_pictures(conn, :none), do: refuse(conn, 404, "not_found", "No pictures are kept under this key")
  defp refuse_pictures(conn, :unknown_run), do: refuse(conn, 404, "not_found", "No such run")
  defp refuse_pictures(conn, :damaged), do: refuse(conn, 410, "damaged", "The pictures kept under this key were damaged, and are removed")
  defp refuse_pictures(conn, :not_a_qa_run), do: refuse(conn, 403, "not_a_qa_run", "Only a QA run reads or keeps the pictures of a base's Gallery")
  defp refuse_pictures(conn, :invalid_key), do: refuse(conn, 422, "invalid_key", "A key is 64 hexadecimal digits")
  defp refuse_pictures(conn, :invalid_piece), do: refuse(conn, 422, "invalid_piece", "Pieces are numbered from 1 to 99")
  defp refuse_pictures(conn, :piece_missing), do: refuse(conn, 422, "piece_missing", "A piece of the pictures is not here")
  defp refuse_pictures(conn, :sha256_differs), do: refuse(conn, 422, "sha256_differs", "The bytes' SHA-256 is not the one named")

  defp refuse_pictures(conn, :too_large),
    do: refuse(conn, 413, "too_large", "The pictures of a base's Gallery are at most #{GalleryBasePictures.max_bytes()} bytes")

  defp refuse_pictures(conn, {:unwritten, reason}),
    do: refuse(conn, 500, "unwritten", "The pictures could not be written: #{:file.format_error(reason)}")

  @doc "Sends a file attached to the run's ticket, one the run's spec names."
  @spec ticket_file(Conn.t(), map()) :: Conn.t()
  def ticket_file(conn, %{"sha256" => sha256}) do
    with {:ok, spec} <- RunSpec.stored(conn.assigns.run_id),
         true <- Enum.any?(Map.get(spec, :ticket_files, []), fn %{files: files} -> Enum.any?(files, &(&1.sha256 == sha256)) end),
         {:ok, path} <- Artifacts.path(sha256) do
      conn |> put_resp_content_type("application/octet-stream") |> send_file(200, path)
    else
      _none -> refuse(conn, 404, "not_found", "The run's ticket has no such file")
    end
  end

  defp report?(%{"seq" => seq, "type" => type, "payload" => payload}), do: is_integer(seq) and seq >= 1 and is_binary(type) and is_map(payload)
  defp report?(_report), do: false

  defp refuse(conn, status, code, message, details \\ []) do
    conn
    |> put_status(status)
    |> json(%{error: Map.merge(%{code: code, message: message}, Map.new(details))})
  end
end
