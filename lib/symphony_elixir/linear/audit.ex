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
  ticket is ingest too, as polling for new tickets is). The ticket is the one the request's
  `issueId` names, else the one its caller names in the request context (`Usage.with_context/2`,
  by id or identifier, as a read by `$id` does), else the run's; it is resolved against the record.
  A request about several tickets (the read by ids) is one entry naming them all in `issue_ids`,
  the filed ones in `filed_issue_ids`, `filed` when one is; the summary counts it under each ticket.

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

    %{
      event_type: @request_type,
      operation: name(operation) || "unnamed",
      access: access,
      transport: Keyword.get(opts, :transport, :graphql),
      caller: Usage.caller_label(Usage.current_caller()),
      tool: Map.get(context, :tool),
      run_id: Map.get(context, :run_id),
      run_kind: Map.get(context, :run_kind),
      outcome: outcome,
      status: Keyword.get(opts, :status),
      sent: Keyword.get(opts, :sent, true),
      duration_ms: duration_ms
    }
    |> Map.merge(ticket_fields(request_tickets(opts, context), context))
    |> write(opts)
  end

  # The tickets a request concerns: the one it names itself (`issueId`), which wins over the
  # context's, as an agent may touch another ticket; else the several the context names
  # (`:issue_ids`, a read by ids); else the context's one ticket. Each is an id or an identifier.
  defp request_tickets(opts, context) do
    cond do
      is_binary(Keyword.get(opts, :issue_id)) -> [Keyword.get(opts, :issue_id)]
      is_list(Map.get(context, :issue_ids)) -> context |> Map.get(:issue_ids) |> Enum.filter(&is_binary/1) |> Enum.uniq()
      true -> [Map.get(context, :issue_id) || Map.get(context, :issue_identifier)] |> Enum.filter(&is_binary/1)
    end
    |> Enum.map(&resolve_ticket(&1, context))
  end

  defp ticket_fields([], context), do: %{issue_id: nil, issue_identifier: nil, repo_key: Map.get(context, :repo_key), filed: false}

  defp ticket_fields([ticket], context) do
    %{ticket | repo_key: ticket.repo_key || Map.get(context, :repo_key)}
  end

  # A request about several tickets is one entry naming them all (`issue_ids`), with the ones
  # Symphony held a record of (`filed_issue_ids`); it is a touch of a filed ticket when one is.
  defp ticket_fields(tickets, context) do
    filed = for %{filed: true} = ticket <- tickets, do: ticket_key(ticket)
    repos = tickets |> Enum.map(& &1.repo_key) |> Enum.uniq()

    %{
      issue_id: nil,
      issue_identifier: nil,
      issue_ids: Enum.map(tickets, &ticket_key/1),
      filed_issue_ids: filed,
      repo_key: if(match?([repo] when is_binary(repo), repos), do: hd(repos), else: Map.get(context, :repo_key)),
      filed: filed != []
    }
  end

  defp ticket_key(ticket), do: ticket.issue_id || ticket.issue_identifier

  # A ticket named by its id or its identifier, resolved against Symphony's record: its id, its
  # identifier, its repo and whether it is filed. The context's own identifier and repo apply when
  # the ticket is the context's.
  defp resolve_ticket(value, context) do
    record = ticket_record(value)
    own = if value in [Map.get(context, :issue_id), Map.get(context, :issue_identifier)], do: context, else: %{}
    {id, identifier} = if identifier?(value), do: {nil, value}, else: {value, nil}

    %{
      issue_id: record_field(record, :issue_id) || id,
      issue_identifier: record_field(record, :issue_identifier) || Map.get(own, :issue_identifier) || identifier,
      repo_key: record_field(record, :repo_key) || Map.get(own, :repo_key),
      filed: filed?(record)
    }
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
  `payload`'s `type`, `action` and the ticket's id and identifier only), what Symphony did with it, and
  `detail`: the observation (`updated`, `unchanged`, `unrouted`, `error`, nil when not observed) or
  the reason it was rejected. The ticket of an `Issue` delivery is its `data.id` and
  `data.identifier`; of another type (a `Comment`) the issue it belongs to, `data.issueId` or
  `data.issue.id` and `data.issue.identifier`.

  `filed` is `opts`' `:filed`, which the webhook controller reads with `delivery_filed?/1` before
  the delivery is observed (an observation may file the ticket); without it, it is read from
  Symphony's record when the entry is written. A delivery with no ticket is not filed.
  """
  @spec record_webhook_delivery(term(), webhook_outcome(), atom() | nil, keyword()) :: :ok
  def record_webhook_delivery(payload, outcome, detail, opts \\ [])
      when outcome in [:acted_on, :unchanged, :dropped, :rejected] do
    {issue_id, issue_identifier} = delivery_ticket(field(payload, "type"), field(payload, "data"))

    %{
      event_type: @webhook_type,
      webhook_type: name(field(payload, "type")) || "unknown",
      action: name(field(payload, "action")) || "unknown",
      issue_id: issue_id,
      issue_identifier: issue_identifier,
      filed: Keyword.get_lazy(opts, :filed, fn -> ticket_filed?(issue_id, issue_identifier) end),
      outcome: outcome,
      detail: detail
    }
    |> write(opts)
  end

  @doc """
  Whether Symphony holds a record of the ticket a webhook delivery concerns (its own for an `Issue`
  delivery, the issue another type belongs to), by its id, else (no id) its identifier. It reads Symphony's
  record only, never Linear; a delivery about no ticket is not filed.
  """
  @spec delivery_filed?(term()) :: boolean()
  def delivery_filed?(payload) do
    {issue_id, issue_identifier} = delivery_ticket(field(payload, "type"), field(payload, "data"))
    ticket_filed?(issue_id, issue_identifier)
  end

  # The ticket's id names it when there is one, as for a request; its identifier only otherwise.
  defp ticket_filed?(nil, nil), do: false
  defp ticket_filed?(nil, issue_identifier), do: filed?(ticket_record(issue_identifier))
  defp ticket_filed?(issue_id, _issue_identifier), do: filed?(ticket_record(issue_id))

  # The ticket of a delivery: an `Issue` delivery's own id and identifier; the issue another type
  # (a `Comment`, an `Attachment`) belongs to, `data.issueId` or `data.issue`; else none.
  defp delivery_ticket("Issue", data), do: {name(field(data, "id")), name(field(data, "identifier"))}

  defp delivery_ticket(_type, data) do
    issue = field(data, "issue")
    {name(field(data, "issueId")) || name(field(issue, "id")), name(field(issue, "identifier"))}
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
         by_ticket: requests |> Enum.flat_map(&per_ticket/1) |> by_ticket(),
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

  # A request about several tickets counts once under each ticket it names, filed or ingest as that
  # ticket was; a request about one ticket or none counts once.
  defp per_ticket(%{"issue_ids" => [_ | _] = ids} = entry) do
    filed = Map.get(entry, "filed_issue_ids") || []
    Enum.map(ids, &Map.merge(entry, %{"issue_id" => &1, "issue_identifier" => nil, "filed" => &1 in filed}))
  end

  defp per_ticket(entry), do: [entry]

  defp by_ticket(entries) do
    entries
    |> grouped(&(Map.get(&1, "issue_id") || Map.get(&1, "issue_identifier")))
    |> Enum.map(fn %{key: key} = row ->
      identifier = Enum.find_value(entries, &(key in [Map.get(&1, "issue_id"), Map.get(&1, "issue_identifier")] and Map.get(&1, "issue_identifier")))
      Map.put(row, :issue_identifier, identifier)
    end)
  end

  defp write(attrs, opts) do
    Writer.record(attrs, Keyword.get(opts, :writer, Writer))
  end

  defp ticket_record(value) do
    stored_record(value) || if(identifier?(value), do: record_by_identifier(value))
  end

  defp stored_record(issue_id) do
    case RunStore.get_ticket_state(issue_id) do
      %{} = stored -> TicketState.normalize(stored)
      _none_or_error -> nil
    end
  end

  # A ticket's identifier (`TP-123`) is looked up among the records' identifiers; a Linear id has
  # no record under that name. A store that can't be read names no record.
  defp record_by_identifier(identifier) do
    with records when is_list(records) <- RunStore.list_all_ticket_states(),
         %{} = record <- Enum.find(records, &(Map.get(&1, :issue_identifier) == identifier)) do
      TicketState.normalize(record)
    else
      _none_or_error -> nil
    end
  end

  defp identifier?(value) when is_binary(value), do: Regex.match?(~r/\A[A-Z][A-Z0-9]*-[0-9]+\z/, value)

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
