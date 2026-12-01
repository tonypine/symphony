defmodule SymphonyElixir.Linear.Audit do
  @moduledoc """
  The audit of every Linear touch point: one durable audit log entry per request Symphony sends to
  Linear, and one per Linear webhook delivery it receives. The audit log (`SymphonyElixir.AuditLog`,
  daily NDJSON files with a hash chain) keeps them across restarts, and `GET /api/v1/audit` reads
  them back with the `caller`, `operation` and `access` filters; `summary/1` counts them.

  A `linear_request` entry is written by the one place each kind of request goes through:
  `SymphonyElixir.Linear.Client.graphql/3` for GraphQL, `SymphonyElixir.Linear.Client.storage/3`
  for a file upload to or a download from Linear's storage, and `record_reported_request/1` for a
  request the macOS app sent itself and reported. It holds the time, the operation name, `read` or
  `write`, the caller (`SymphonyElixir.Linear.Usage`'s tag) and the agent tool, the ticket when the
  request concerns one, the repo, the run id and run kind when a run made it, the outcome (`ok`,
  `error` or `rate_limited`) and the duration. It holds names and ids only: never the variables, a
  body, a URL, a header or a token.

  `filed` says whether Symphony held a record of the ticket (`SymphonyElixir.RunStore`) when the
  request was sent: a touch of a filed ticket, else the ingest of a new one (a request about no
  ticket is ingest too, as polling for new tickets is).

  A `linear_webhook_delivery` entry holds the delivery's type and action, the ticket, and what
  Symphony did with it (`acted_on`, `unchanged`, `dropped` or `rejected`).

  Entries are written through `SymphonyElixir.AuditLog.Writer`, so a request never waits on the
  audit log's lock; the writer writes its queue before it stops.
  """

  alias SymphonyElixir.{AuditLog, RunStore, TicketState}
  alias SymphonyElixir.AuditLog.Writer
  alias SymphonyElixir.Linear.Usage

  @request_type "linear_request"
  @webhook_type "linear_webhook_delivery"
  @max_name_length 120

  @type access :: :read | :write
  @type outcome :: :ok | :error | :rate_limited
  @type webhook_outcome :: :acted_on | :unchanged | :dropped | :rejected

  @doc "The event type of a Linear request's entry."
  @spec request_type() :: String.t()
  def request_type, do: @request_type

  @doc "The event type of a Linear webhook delivery's entry."
  @spec webhook_type() :: String.t()
  def webhook_type, do: @webhook_type

  @doc """
  Writes one `linear_request` entry for a request of `operation` that took `duration_ms` and ended in
  `outcome`, for the current process's caller and request context (`SymphonyElixir.Linear.Usage`).
  `opts`: `:transport` (`graphql`, `upload`, `download`), `:status` (the HTTP status), `:sent`
  (false when nothing left Symphony: the local rate-limit gate refused it, or no key), `:issue_id`
  (the ticket the request itself names, which wins over the context's), `:writer` (the audit writer).
  """
  @spec record_request(String.t() | nil, access(), outcome(), non_neg_integer(), keyword()) :: :ok
  def record_request(operation, access, outcome, duration_ms, opts \\ []) when access in [:read, :write] do
    context = Usage.current_context()
    # The ticket the request itself names wins over the run's: an agent may touch another ticket.
    issue_id = Keyword.get(opts, :issue_id) || Map.get(context, :issue_id)
    record = ticket_record(issue_id)
    own = if issue_id == Map.get(context, :issue_id), do: context, else: %{}

    %{
      event_type: @request_type,
      operation: name(operation) || "unnamed",
      access: access,
      transport: Keyword.get(opts, :transport, :graphql),
      caller: Usage.caller_label(Usage.current_caller()),
      tool: Map.get(context, :tool),
      issue_id: issue_id,
      issue_identifier: Map.get(own, :issue_identifier) || record_field(record, :issue_identifier),
      repo_key: Map.get(own, :repo_key) || record_field(record, :repo_key) || Map.get(context, :repo_key),
      run_id: Map.get(context, :run_id),
      run_kind: Map.get(context, :run_kind),
      filed: filed?(record),
      outcome: outcome,
      status: Keyword.get(opts, :status),
      sent: Keyword.get(opts, :sent, true),
      duration_ms: duration_ms
    }
    |> write(opts)
  end

  @doc """
  Writes the `linear_request` entry of a request the macOS app sent to Linear itself and reported
  (`POST /api/v1/control/audit/linear`): only the operation, read or write, the outcome, the HTTP
  status and the duration are taken from the report, under the caller `mac_app`.
  """
  @spec record_reported_request(map(), keyword()) :: :ok | {:error, :invalid_report}
  def record_reported_request(report, opts \\ []) when is_map(report) do
    with operation when is_binary(operation) <- name(Map.get(report, "operation")),
         {:ok, access} <- enum(Map.get(report, "access"), ~w(read write)a),
         {:ok, outcome} <- enum(Map.get(report, "outcome"), ~w(ok error rate_limited)a),
         {:ok, duration_ms} <- non_negative(Map.get(report, "duration_ms")),
         {:ok, status} <- optional_status(Map.get(report, "status")) do
      Usage.with_caller(:mac_app, fn ->
        record_request(operation, access, outcome, duration_ms, Keyword.merge([status: status], opts))
      end)
    else
      _invalid -> {:error, :invalid_report}
    end
  end

  @doc """
  Writes one `linear_webhook_delivery` entry: the delivery's `type`, `action` and ticket (read from
  `payload`'s `type`, `action`, `data.id` and `data.identifier` only), what Symphony did with it, and
  `detail`: the observation (`updated`, `unchanged`, `unrouted`, `error`, nil when not observed) or
  the reason it was rejected.
  """
  @spec record_webhook_delivery(term(), webhook_outcome(), atom() | nil, keyword()) :: :ok
  def record_webhook_delivery(payload, outcome, detail, opts \\ [])
      when outcome in [:acted_on, :unchanged, :dropped, :rejected] do
    data = field(payload, "data")
    issue_id = name(field(data, "id"))

    %{
      event_type: @webhook_type,
      webhook_type: name(field(payload, "type")) || "unknown",
      action: name(field(payload, "action")) || "unknown",
      issue_id: issue_id,
      issue_identifier: name(field(data, "identifier")),
      filed: if(issue_id, do: detail == :unchanged),
      outcome: outcome,
      detail: detail
    }
    |> write(opts)
  end

  @doc """
  What a delivery's observation (`SymphonyElixir.TicketObservation.observe_delivery/2`) means for the
  audit: a filed or updated record is `acted_on`; a ticket Symphony already holds, one no repo takes
  and a delivery not observed (another type, a removal) are `dropped`; a failed observation is
  `unchanged`.
  """
  @spec webhook_outcome(atom() | nil) :: webhook_outcome()
  def webhook_outcome(:updated), do: :acted_on
  def webhook_outcome(:error), do: :unchanged
  def webhook_outcome(_unchanged_unrouted_or_nil), do: :dropped

  @doc "Whether a GraphQL document is a mutation (`write`) or a query (`read`)."
  @spec access(String.t()) :: access()
  def access(query) when is_binary(query) do
    if Regex.match?(~r/\A\s*(#[^\n]*\n\s*)*mutation\b/, query), do: :write, else: :read
  end

  @doc """
  The Linear entries from `from` to `to` (and `since`/`until`), counted: the requests in all, by
  ticket, by caller and by operation, each with its reads apart from its writes and its touches of
  a filed ticket apart from ingest, and the webhook deliveries by outcome. `opts` are those of
  `SymphonyElixir.AuditLog.query/1`.
  """
  @spec summary(keyword()) :: {:ok, map()} | {:error, term()}
  def summary(opts \\ []) when is_list(opts) do
    with {:ok, stream} <- opts |> Keyword.delete(:event_type) |> AuditLog.query() do
      {requests, deliveries} =
        stream
        |> Stream.filter(&(Map.get(&1, "event_type") in [@request_type, @webhook_type]))
        |> Enum.split_with(&(Map.get(&1, "event_type") == @request_type))

      {:ok,
       %{
         requests: Map.put(counts(requests), :sent, Enum.count(requests, &(Map.get(&1, "sent") != false))),
         by_ticket: requests |> grouped(&Map.get(&1, "issue_id")) |> Enum.map(&put_identifier(&1, requests)),
         by_caller: grouped(requests, &Map.get(&1, "caller")),
         by_operation: grouped(requests, &Map.get(&1, "operation")),
         webhook_deliveries: %{
           total: length(deliveries),
           by_outcome: deliveries |> Enum.frequencies_by(&Map.get(&1, "outcome")) |> Map.new(fn {key, count} -> {to_string(key), count} end)
         }
       }}
    end
  end

  defp counts(entries) do
    filed = Enum.filter(entries, &(Map.get(&1, "filed") == true))
    ingest = Enum.reject(entries, &(Map.get(&1, "filed") == true))
    Map.merge(access_counts(entries), %{filed: access_counts(filed), ingest: access_counts(ingest)})
  end

  defp access_counts(entries) do
    %{
      total: length(entries),
      reads: Enum.count(entries, &(Map.get(&1, "access") == "read")),
      writes: Enum.count(entries, &(Map.get(&1, "access") == "write"))
    }
  end

  defp grouped(entries, key_fun) do
    entries
    |> Enum.group_by(&(key_fun.(&1) || "none"))
    |> Enum.map(fn {key, group} -> Map.put(counts(group), :key, key) end)
    |> Enum.sort_by(&{-&1.total, &1.key})
  end

  defp put_identifier(%{key: issue_id} = row, requests) do
    identifier = Enum.find_value(requests, &(Map.get(&1, "issue_id") == issue_id and Map.get(&1, "issue_identifier")))
    Map.put(row, :issue_identifier, identifier || nil)
  end

  defp write(attrs, opts) do
    Writer.record(attrs, Keyword.get(opts, :writer, Writer))
  end

  defp ticket_record(issue_id) when is_binary(issue_id) do
    case RunStore.get_ticket_state(issue_id) do
      %{} = stored -> TicketState.normalize(stored)
      _none_or_error -> nil
    end
  end

  defp ticket_record(_issue_id), do: nil

  defp record_field(nil, _field), do: nil
  defp record_field(record, field), do: Map.get(record, field)

  defp filed?(%{observed_at: observed_at}), do: observed_at != nil
  defp filed?(_none), do: false

  defp name(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> String.slice(trimmed, 0, @max_name_length)
    end
  end

  defp name(_value), do: nil

  defp enum(value, allowed) when is_binary(value) do
    case Enum.find(allowed, &(Atom.to_string(&1) == value)) do
      nil -> :error
      atom -> {:ok, atom}
    end
  end

  defp enum(_value, _allowed), do: :error

  defp non_negative(value) when is_integer(value) and value >= 0, do: {:ok, value}
  defp non_negative(_value), do: :error

  defp optional_status(nil), do: {:ok, nil}
  defp optional_status(status) when is_integer(status) and status in 100..599, do: {:ok, status}
  defp optional_status(_status), do: :error

  defp field(%{} = map, key), do: Map.get(map, key)
  defp field(_value, _key), do: nil
end
