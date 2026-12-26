defmodule SymphonyElixir.TicketServices do
  @moduledoc """
  The services a ticket's runs start with (a database, a cache, a queue, file storage), as the Conductor attached
  them, and what the Conductor reads of a ticket's services.

  A service starts for a run only when it is asked for. The Conductor asks at planning: its answer
  names the services the plan's checks need (`services`, `SymphonyElixir.Conductor.Answer`), and
  `attach/4` records them on the ticket (`services.attached`, the whole list each time: the newest
  one counts, and an empty list attaches none). Every later run of the ticket on a host then starts
  with them: its spec carries them resolved (`for_run/2`, `SymphonyElixir.RemoteRuns.RunSpec`), the
  runner has the host agent start them before the walk, and the run's agent finds them running
  (`SymphonyElixir.Runner.RunServices`). What the Conductor missed, the run's agent starts itself
  with `start_service`.

  A name is one the repository's manifest declares, a known name (`redis`, `postgres`, `file-storage`) or a Docker
  Hub image, as `start_service` reads it (`SymphonyElixir.Runner.AppServices.named/3`).

  `read/3` is the Conductor's `services` tool (`SymphonyElixir.AgentTools.Services`): for every
  service of the ticket or the one named, whether the manifest declares it, whether it is attached,
  whether it runs in the ticket's run that is working now, and its host, port and variables, in the
  shape the run's own `services` tool answers.
  """

  alias SymphonyElixir.{RepoManifest, TicketEvents}
  alias SymphonyElixir.Runner.AppServices

  @type_name "services.attached"
  @max 8

  @doc "The most services a ticket's runs start with."
  @spec max() :: pos_integer()
  def max, do: @max

  @doc """
  Attaches `names` to the ticket's runs, in place of the ones attached before. Names
  `AppServices.named/3` refuses are left out and returned as `dropped`, each with why; the list is
  recorded only when it differs from the one attached. `opts` are `TicketEvents.record/5`'s, and
  `junction`, the Conductor's turn.
  """
  @spec attach(String.t(), String.t(), [String.t()], keyword()) ::
          {:ok, %{attached: [String.t()], dropped: [String.t()]}} | {:error, term()}
  def attach(repo_key, issue_id, names, opts \\ []) when is_list(names) do
    {junction, opts} = Keyword.pop(opts, :junction)
    {kept, dropped} = names |> Enum.uniq() |> Enum.take(@max) |> Enum.split_with(&match?({:ok, _service}, AppServices.named(&1)))
    dropped = for name <- dropped, {:error, why} <- [AppServices.named(name)], do: why

    if kept == attached(issue_id) do
      {:ok, %{attached: kept, dropped: dropped}}
    else
      payload = Map.reject(%{services: kept, junction: junction}, fn {_key, value} -> is_nil(value) end)
      with {:ok, _event} <- TicketEvents.record(repo_key, issue_id, @type_name, payload, opts), do: {:ok, %{attached: kept, dropped: dropped}}
    end
  end

  @doc "The names attached to the ticket's runs now: the newest `services.attached`'s, none for a ticket with no such event."
  @spec attached(String.t()) :: [String.t()]
  def attached(issue_id) do
    case events(issue_id, [@type_name]) do
      [] -> []
      attachments -> attachments |> Enum.max_by(& &1.seq) |> Map.get(:payload) |> Map.get(:services, [])
    end
  end

  @doc """
  The services a run of the ticket starts with, as its spec carries them: the attached names,
  each resolved with the repository's `manifest`, once per service name.
  """
  @spec for_run(String.t(), RepoManifest.t() | nil) :: [AppServices.service()]
  def for_run(issue_id, manifest) do
    resolved = for name <- attached(issue_id), {:ok, service} <- [AppServices.named(name, %{}, manifest)], do: service
    Enum.uniq_by(resolved, & &1.name)
  end

  @doc """
  What the Conductor reads of the ticket's services (see the moduledoc): `{:ok, [details]}` for
  all of them (declared, attached or running), or for the one `name` asks for; `{:error, detail}`
  for a name that is no service.
  """
  @spec read(String.t(), RepoManifest.t() | nil, String.t() | nil) :: {:ok, [map()]} | {:error, String.t()}
  def read(issue_id, manifest, name \\ nil) do
    declared = AppServices.declared(manifest)
    attached = for_run(issue_id, manifest)
    running = running(issue_id)

    case name do
      nil ->
        known = Enum.uniq_by(declared ++ attached, & &1.name)
        only_running = for {service, image} <- running, not Enum.any?(known, &(&1.name == service)), do: %{name: service, image: image, env: %{}}
        {:ok, Enum.map(known ++ only_running, &details(&1, declared, attached, running))}

      name ->
        with {:ok, service} <- AppServices.named(name, %{}, manifest), do: {:ok, [details(service, declared, attached, running)]}
    end
  end

  defp details(service, declared, attached, running) do
    %{
      "service" => service.name,
      "image" => Map.get(running, service.name, service.image),
      "declared" => Enum.any?(declared, &(&1.name == service.name)),
      "attached" => Enum.any?(attached, &(&1.name == service.name)),
      "running" => Map.has_key?(running, service.name),
      "host" => service.name,
      "port" => service[:port],
      "env" => AppServices.connection_env(service)
    }
  end

  # The services started in the ticket's newest run on a host, while that run has not ended: each
  # service's name and the image it runs.
  defp running(issue_id) do
    runs = events(issue_id, ~w(run.dispatched run.finished run.removed service.started))

    case runs |> Enum.filter(&(&1.type == "run.dispatched")) |> Enum.max_by(& &1.seq, fn -> nil end) do
      nil ->
        %{}

      %{payload: %{run_id: run_id}} ->
        runs |> Enum.filter(&(&1.payload[:run_id] == run_id)) |> started()
    end
  end

  # The services a run's events started, none once it ended.
  defp started(of_run) do
    if Enum.any?(of_run, &(&1.type in ~w(run.finished run.removed))),
      do: %{},
      else: for(%{type: "service.started", payload: payload} <- of_run, into: %{}, do: {payload.service, payload.image})
  end

  defp events(issue_id, types) do
    with {:error, _reason} <- TicketEvents.query(issue_id, types: types, limit: :all), do: []
  end
end
