defmodule SymphonyElixir.DesignAttachments do
  @moduledoc """
  The design files attached to a ticket in Linear (its HTML screens and images), kept on the
  ticket's record when Symphony files it, so nothing reads them back from Linear afterwards.

  `store/3` runs as the ticket enters Symphony's record: Grooming's first ask
  (`SymphonyElixir.Conductor.Grooming.record_ask/5`) and a sub-ticket the Conductor creates. It reads
  the ticket's attachments once, downloads each design file, keeps its bytes in the artifact store
  (`SymphonyElixir.Artifacts`) and records one `design.stored` event that names them, with the
  artifacts on the event. `list/1` reads them back from that event: QA's design step
  (`SymphonyElixir.QaAgent.Design`) takes the files from there.

  Only files on `uploads.linear.app` are downloaded, and the Linear key is sent to that host alone.
  When a ticket has several attachments with the same title (a revised `screens.html` attached
  again), only the newest is kept. A failed read or download is logged and skipped, and never stops
  the filing. A ticket whose record already holds a `design.stored` is not read again, so a second
  try stores nothing twice. A ticket with no design attachment records nothing.
  """

  require Logger

  alias SymphonyElixir.{Artifacts, Config, RunStore, Secret, TicketEvents, TicketRecord}
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Linear.Client
  alias SymphonyElixir.Linear.Usage, as: LinearUsage
  alias SymphonyElixir.TicketEvents.Event

  @type_name "design.stored"
  @attachment_first 50
  @max_files 20
  @max_file_bytes 20 * 1024 * 1024
  @upload_host "uploads.linear.app"
  @extensions ~w(.html .htm .png .jpg .jpeg .gif .webp .svg)

  @attachments_query """
  query SymphonyDesignAttachments($id: String!, $first: Int!) {
    issue(id: $id) {
      identifier
      attachments(first: $first) {
        nodes { title url createdAt }
      }
    }
  }
  """

  @typedoc "A design file on a ticket's record: its title in Linear, its extension, its artifact and the ticket's identifier."
  @type file :: %{title: String.t(), extension: String.t(), artifact: String.t(), identifier: String.t() | nil}

  @doc """
  Copies the design files attached to the ticket `issue` (its `id`, and its `identifier` when known)
  onto `repo_key`'s record of it, and returns the files stored. Returns `[]` when the repository's
  tracker is not Linear, when the record already holds them, or when none is attached.

  Options: `:settings` (the repository's settings, default `SymphonyElixir.Config.settings_for_repo/1`),
  `:linear_client` (as `SymphonyElixir.Linear.Client.graphql/3`) and `:download_client` (as
  `Req.get/2`).
  """
  def store(repo_key, issue, opts \\ [])

  @spec store(String.t() | nil, map(), keyword()) :: [file()]
  # Its Linear requests, the read and each download, are audited as this ticket's.
  def store(repo_key, %{id: issue_id} = issue, opts) when is_binary(repo_key) and is_binary(issue_id) do
    ticket = %{issue_id: issue_id, issue_identifier: Map.get(issue, :identifier), repo_key: repo_key}
    LinearUsage.with_context(ticket, fn -> store_files(repo_key, issue, opts) end)
  end

  def store(_repo_key, _issue, _opts), do: []

  defp store_files(repo_key, %{id: issue_id} = issue, opts) do
    with %Schema{tracker: %{kind: "linear"} = tracker} <- settings(repo_key, opts),
         [] <- stored_events(issue_id),
         {:ok, identifier, attachments} <- attachments(issue_id, opts) do
      identifier = identifier || Map.get(issue, :identifier)
      api_key = Secret.unwrap(tracker.api_key)
      dir = Path.join(System.tmp_dir!(), "symphony-design-#{System.unique_integer([:positive])}")

      try do
        files =
          for attachment <- attachments,
              file = copy(repo_key, issue_id, identifier, attachment, dir, api_key, opts),
              do: file

        record(repo_key, issue_id, files)
      after
        File.rm_rf(dir)
      end
    else
      {:error, reason} ->
        Logger.warning("Could not read the design attachments of issue_id=#{issue_id}: #{inspect(reason)}")
        []

      _not_linear_or_stored ->
        []
    end
  end

  @doc "The design files on the record of the ticket `issue_id`, as `store/3` kept them."
  @spec list(String.t() | nil) :: [file()]
  def list(issue_id) when is_binary(issue_id) do
    for %Event{payload: payload} <- stored_events(issue_id), file <- Map.get(payload, :files, []) do
      %{title: field(file, :title), extension: field(file, :extension), artifact: field(file, :artifact), identifier: Map.get(payload, :identifier)}
    end
  end

  def list(_issue_id), do: []

  defp settings(repo_key, opts) do
    case Keyword.fetch(opts, :settings) do
      {:ok, settings} -> settings
      :error -> repo_settings(Config.settings_for_repo(repo_key))
    end
  end

  defp repo_settings({:ok, settings}), do: settings
  defp repo_settings(_error), do: nil

  defp stored_events(issue_id), do: issue_id |> RunStore.list_ticket_events(types: [@type_name]) |> List.wrap()

  # Linear is read by the ticket's `linear` reference; a ticket with none has no attachments there.
  defp attachments(issue_id, opts) do
    case TicketRecord.linear_id(issue_id) do
      {:ok, linear_id} -> linear_attachments(linear_id, opts)
      :none -> {:ok, nil, []}
    end
  end

  defp linear_attachments(linear_id, opts) do
    linear_client = Keyword.get(opts, :linear_client, &Client.graphql/3)

    case linear_client.(@attachments_query, %{id: linear_id, first: @attachment_first}, []) do
      {:ok, %{"data" => %{"issue" => %{} = issue}}} ->
        nodes =
          (get_in(issue, ["attachments", "nodes"]) || [])
          |> Enum.filter(&design_attachment?/1)
          |> Enum.sort_by(&(&1["createdAt"] || ""), :desc)
          |> Enum.uniq_by(& &1["title"])
          |> Enum.take(@max_files)

        {:ok, issue["identifier"], nodes}

      {:ok, body} ->
        {:error, {:unexpected_response, body}}

      {:error, _reason} = error ->
        error
    end
  end

  defp design_attachment?(%{"title" => title, "url" => url}) when is_binary(title) and is_binary(url) do
    upload_url?(url) and extension(title, url) != nil
  end

  defp design_attachment?(_attachment), do: false

  defp upload_url?(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: @upload_host} -> true
      _uri -> false
    end
  end

  # The title is the file's name when `linear_attach_file` attached it; the URL path may carry it too.
  defp extension(title, url) do
    [title, URI.parse(url).path || ""]
    |> Enum.map(&String.downcase(Path.extname(&1)))
    |> Enum.find(&(&1 in @extensions))
  end

  defp copy(repo_key, issue_id, identifier, %{"title" => title, "url" => url}, dir, api_key, opts) do
    download_client = Keyword.get(opts, :download_client, &Req.get/2)
    headers = if is_binary(api_key), do: [{"authorization", api_key}], else: []
    path = Path.join(dir, "#{System.unique_integer([:positive])}#{extension(title, url)}")

    with {:ok, body} <- download(download_client, url, headers),
         :ok <- File.mkdir_p(dir),
         :ok <- File.write(path, body),
         {:ok, %{id: id}} <- Artifacts.ingest(path, %{repo_key: repo_key, issue_id: issue_id, kind: "file", label: title}, roots: [dir]) do
      %{title: title, extension: extension(title, url), artifact: id, identifier: identifier}
    else
      {:error, reason} ->
        Logger.warning("Could not keep the design file #{inspect(title)} of #{identifier || issue_id}: #{inspect(reason)}")
        nil
    end
  end

  # The download goes through `Client.storage/2`, which writes its Linear audit entry.
  defp download(download_client, url, headers) do
    get = fn -> download_client.(url, headers: headers, decode_body: false, retry: false, receive_timeout: 30_000) end

    case Client.storage(:download, get) do
      {:ok, %{status: 200, body: body}} when is_binary(body) and byte_size(body) <= @max_file_bytes -> {:ok, body}
      {:ok, %{status: 200, body: body}} when is_binary(body) -> {:error, {:too_large, byte_size(body)}}
      {:ok, %{status: status}} -> {:error, {:http_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp record(_repo_key, _issue_id, []), do: []

  defp record(repo_key, issue_id, files) do
    payload = %{files: Enum.map(files, &Map.take(&1, [:title, :extension, :artifact])), identifier: hd(files).identifier}

    with {:error, reason} <- TicketEvents.record(repo_key, issue_id, @type_name, payload, artifacts: Enum.map(files, & &1.artifact)),
         do: Logger.warning("Could not record the design files of issue_id=#{issue_id}: #{inspect(reason)}")

    files
  end

  # A payload validated on write has atom keys; a stored record may have kept strings.
  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
end
