defmodule SymphonyElixir.Infrastructure.EnvironmentMove do
  @moduledoc """
  A site going from one host to another with its data, which a person asks for (`plan/2` says what would happen and
  changes nothing, `start/3` does what was read).

  The version that is live is started on the new host beside the one that serves, the site is stopped on the old host
  behind a maintenance page, its data is copied and compared, and only then do visitors go to the new host.
  `SymphonyElixir.Infrastructure.DeployRunner` moves it on (`advance/2`), a stage at a time, each kept before anything
  of it is done, so that Symphony restarting goes on from the row:

  - `start_beside`: the new host downloads the version and starts empty data services, which take no write
    (`SymphonyElixir.Infrastructure.Deploys` carries the version there, held by its agent);
  - `stop_writes`: the old host starts the site's maintenance page (`Compose.maintenance/3`) beside the site, and once
    it answers (`saving_off_at`) stops every service of the site, its data running for the copy and taking no write;
  - `copy`: the data goes from one host to the other (`SymphonyElixir.Infrastructure.DataCopy`);
  - `check`: both read the same bytes, rows and keys, and the version starts on the new host;
  - `switch` and `check_public`: the address goes to it, and answers from outside;
  - `allow_writes`: the site is on the new host from here on, and saves there once its agent says so.

  **The hold.** From `saving_off_at` to the switch, nothing of the old site runs that could write: its app and worker
  containers are stopped, whatever its database account could do, and visitors of the old host get the maintenance page
  (503, `Retry-After`), which answers by the public service's name on the edge network, so no rule of the tunnel
  changes. The data's read-only setting stays under it as a second layer: it costs nothing, the new host needs it
  anyway, and it holds a move the release before had begun.

  **One side writes.** What each host's data may do is made from the row (`site_data/2`), and the write that begins
  `allow_writes` makes the new version live, the new data writable and the old data stopped, all at once. Until then the
  new data takes no write and any failure gives the old site its writes back, its address first when it was switched.
  After it there is no way back by itself: the old data would be older than the new.

  The old data's containers are stopped and stay with their volumes until a person has them removed
  (`remove_old_copy/2`).
  """

  alias SymphonyElixir.Infrastructure.{
    Compose,
    DataCopy,
    Deploy,
    DeployAddresses,
    DeployPlan,
    DeployRunner,
    Deploys,
    Entity,
    Environment,
    EnvironmentRevision,
    Host,
    HostReading,
    Move,
    Store
  }

  alias SymphonyElixir.TicketEvents

  # From here on the site is on the new host.
  @moved ["allow_writes"]
  # Those the new version runs in while the move can still fail.
  @proving ~w(check switch check_public)
  # The old site does not save: its maintenance page is up, and once it answers the site is stopped.
  @saving_off ~w(stop_writes copy check switch check_public)
  # How long the old host may take to show the maintenance page and stop the site, the new one to have its empty data
  # ready, and the old site, given back, to be healthy before the move says it did not come back.
  @writes_seconds 5 * 60
  # How long a maintenance page started again is left to start before it may be started once more.
  @page_restart_seconds 60
  # A copy that Symphony's restart ended is started again this many times.
  @most_copies 5
  # Saving is off for the passes of both agents, the version's start and the address's answers, and while the data goes.
  @fixed_seconds 90
  @copied_bytes_a_second 8 * 1024 * 1024

  @typedoc "A move's record."
  @type move :: Entity.record()

  @typedoc """
  What was read: `steps` are what will happen, in a person's words, `saving_off_seconds` about how long the site can't
  save, `data` each data service with its `bytes`, `blocked` why it can't be done (empty when it can), and `digest` what
  `start/3` takes.
  """
  @type reading :: %{
          from: String.t(),
          to: String.t(),
          steps: [String.t()],
          saving_off_seconds: non_neg_integer(),
          data: [%{service: String.t(), bytes: non_neg_integer() | nil}],
          blocked: [String.t()],
          digest: String.t()
        }

  @type refusal :: {:error, {:not_found, String.t()} | {:cannot_move, [String.t()]} | term()}

  # Asking for a move

  @doc "What moving the environment to the host `host_id` would do. It changes nothing."
  @spec plan(String.t(), String.t()) :: {:ok, reading()} | refusal()
  def plan(environment_id, host_id) when is_binary(environment_id) and is_binary(host_id) do
    with {:ok, subject} <- subject(environment_id, host_id) do
      case deploy_plan(subject, Entity.new_id(Deploy.prefix(), now())) do
        {:ok, plan} -> {:ok, reading(subject, plan, [])}
        {:error, {:cannot_deploy, problems}} -> {:ok, reading(subject, nil, Enum.map(problems, & &1.message))}
      end
    end
  end

  @doc """
  Moves the environment to the host `host_id` as `plan/2` read it, when `confirmed` is its digest and nothing changed
  since. The same asked again answers the move that runs. `by` is who asked.
  """
  @spec start(String.t(), String.t(), %{confirmed: String.t(), by: String.t() | nil}) :: {:ok, move()} | refusal()
  def start(environment_id, host_id, %{confirmed: confirmed, by: by}) when is_binary(environment_id) and is_binary(host_id) do
    id = Entity.new_id(Deploy.prefix(), now())

    with nil <- find_running_to(environment_id, host_id),
         {:ok, subject} <- subject(environment_id, host_id),
         {:ok, plan} <- deploy_plan(subject, id),
         {:digest, ^confirmed} <- {:digest, digest(subject, plan)},
         :ok <- Deploys.passwords(subject.environment, plan),
         {:ok, move, _events} <- Store.write(fn -> insert(subject, plan, %{deploy_id: id, by: by}, now()) end) do
      :ok = DeployRunner.wake()
      {:ok, move}
    else
      %{id: _move_id} = running -> {:ok, running}
      {:digest, _another} -> refuse("What is there changed since it was read: read it again.")
      {:error, {:cannot_deploy, problems}} -> refuse(Enum.map(problems, & &1.message))
      refused -> refused
    end
  end

  @doc "Ends the move `id`, which `by` no longer wants: the site stays where it is, and saves there again. Refused once the site is on the new host."
  @spec undo(String.t(), String.t() | nil) :: :ok | refusal()
  def undo(id, by) when is_binary(id) do
    result =
      Store.write(fn ->
        case Store.get(Move, id) do
          nil ->
            {:error, {:not_found, id}}

          %{state: "running", stage: stage} when stage in @moved ->
            refuse("The site is on its new host already, and may have saved there. Move it back instead.")

          %{state: "running"} ->
            {:ok, move} = Store.update(Move, id, %{stopped_by: by || "A person"}, now())
            {:ok, move, []}

          _ended ->
            refuse("The move has ended.")
        end
      end)

    with {:ok, _move, _events} <- result, do: DeployRunner.wake()
  end

  @doc """
  Has the old host remove the data the move `id` left there, its volumes too. `confirmed` is the name of the site
  (`<repository> <environment>`), which a person types or presses: it can't be undone.
  """
  @spec remove_old_copy(String.t(), String.t()) :: :ok | refusal()
  def remove_old_copy(id, confirmed) when is_binary(id) and is_binary(confirmed) do
    now = now()

    result =
      Store.write(fn ->
        with %{} = move <- Store.get(Move, id) || {:error, {:not_found, id}},
             %{old_copy: "kept", state: "done"} <- move,
             ^confirmed <- site_name(move) do
          {:ok, move} = Store.update(Move, id, %{old_copy: "removing"}, now)
          {:ok, move, [event("infrastructure.move_step", move, now)]}
        else
          {:error, reason} -> {:error, reason}
          %{} -> refuse("There is no old copy of its data to remove.")
          name -> refuse("To remove the old copy of #{name}'s data, confirm it by that name.")
        end
      end)

    with {:ok, move, _events} <- result, do: Deploys.tell(move.from_host_id)
  end

  defp find_running_to(environment_id, host_id) do
    Store.read(fn -> Enum.find(Store.where(Move, :environment_id, environment_id), &(&1.state == "running" and &1.to_host_id == host_id)) end)
  end

  defp subject(environment_id, host_id), do: Store.read(fn -> stored_subject(environment_id, host_id) end)

  defp stored_subject(environment_id, host_id) do
    with %{} = environment <- Store.get(Environment, environment_id) || {:error, {:not_found, environment_id}},
         nil <- Map.get(environment, :removal) && refuse("#{environment.name} is being removed."),
         nil <- find_unfinished(environment_id),
         %{} = live <- Deploys.live(environment_id) || refuse("#{name(environment)} is not live: deploy it first."),
         %{commit: commit} when is_binary(commit) <- live,
         %{kind: kind} = to <- Store.get(Host, host_id) || refuse("The host to move to is gone: choose another."),
         true <- kind != "machine" || refuse("#{to.name} is a machine: choose a VM on it."),
         false <- live.host_id == host_id,
         nil <- if(Deploys.undoing_migrations?(live), do: refuse("The migrations of #{environment.name} are being undone.")),
         from = Store.get(Host, live.host_id),
         nil <- Enum.find(Store.where(Deploy, :host_id, from.id) ++ Store.where(Deploy, :host_id, to.id), &(&1.state == "running")),
         nil <- Enum.find(Store.where(Move, :environment_id, environment_id), &(&1.from_host_id == host_id and &1.old_copy in ["kept", "removing"])) do
      revision = Store.get(EnvironmentRevision, live.revision_id)
      deploys = Deploys.of_environment(environment_id)
      {:ok, %{environment: environment, revision: revision, live: live, deploys: deploys, from: from, to: to}}
    else
      {:error, reason} -> {:error, reason}
      true -> refuse("The site is on that host already.")
      %{state: "done", to_host_id: _host_id} = earlier -> refuse("#{host_name(host_id)} still holds the site's data from before it moved on #{date(earlier.finished_at)}: remove that copy first.")
      %{to_host_id: _host_id} = unfinished -> refuse(busy_message(unfinished))
      %{commit: nil} -> refuse("The site was started by hand: deploy it once, then move it.")
      %{state: "running"} = deploy -> refuse(Deploys.busy_message(deploy))
    end
  end

  # The version that is live, as it was set when it was deployed, on the other host and beside data of Symphony's own.
  defp deploy_plan(%{environment: environment, revision: revision, to: to, from: from, live: live, deploys: deploys}, id) do
    with :ok <- carries(from),
         :ok <- carries(to),
         :ok <- sends_files(from, live) do
      DeployPlan.build(%{environment: Map.put(environment, :adopted_data, nil), revision: revision, host: to, live: live, deploys: deploys}, %{id: id, commit: live.commit, moving?: true})
    end
  end

  defp carries(host) do
    cond do
      DeployPlan.silent?(host) -> cannot("#{host.name} is offline: turn it on, or check its connection.")
      get_in(host, [:last_report, "moves_sites"]) != true -> cannot("The agent on #{host.name} is too old to move a site: it updates itself within minutes, so check again then.")
      true -> :ok
    end
  end

  # The new host is asked by its plan, which also knows how much disk the files take there.
  defp sends_files(from, live) do
    problem = if "file-storage" in live.plan["data_services"], do: DeployPlan.file_storage_problem(from, 0)
    if problem, do: {:error, {:cannot_deploy, [problem]}}, else: :ok
  end

  defp cannot(sentence), do: {:error, {:cannot_deploy, [DeployPlan.problem(sentence)]}}

  defp reading(%{from: from, to: to} = subject, plan, blocked) do
    data = if blocked == [], do: data_sizes(subject, plan), else: []
    off = if plan && plan["data_services"] != [], do: @fixed_seconds + div(Enum.sum(Enum.map(data, &(&1.bytes || 0))), @copied_bytes_a_second), else: 0

    %{
      from: from.name,
      to: to.name,
      steps: if(plan, do: for({_name, title} <- titles(from.name, to.name, plan["data_services"]), do: title), else: []),
      saving_off_seconds: off,
      data: data,
      blocked: blocked,
      digest: if(plan, do: digest(subject, plan), else: "")
    }
  end

  # How much there is to copy, nil for what the host does not say.
  defp data_sizes(_subject, %{"data_services" => []}), do: []

  defp data_sizes(%{from: from, environment: environment}, %{"data_services" => services}) do
    sizes =
      case HostReading.data_sizes(from.id, data_project(environment)) do
        {:ok, sizes} -> sizes
        {:error, _unread} -> %{}
      end

    for service <- services, do: %{service: service, bytes: sizes[service]}
  end

  # What a person confirms: anything else there by then is another move.
  defp digest(%{environment: environment, live: live, from: from, to: to}, plan) do
    confirmed = {environment.id, live.id, from.id, to.id, plan["images"], plan["services"], plan["data_services"], plan["address"], plan["more_addresses"]}
    :sha256 |> :crypto.hash(:erlang.term_to_binary(confirmed, [:deterministic])) |> Base.encode16(case: :lower)
  end

  defp insert(%{environment: environment, live: live, from: from, to: to}, plan, %{deploy_id: deploy_id, by: by}, now) do
    live_id = live.id

    case stored_subject(environment.id, to.id) do
      {:ok, %{live: %{id: ^live_id}}} ->
        move =
          Entity.new(
            Move,
            %{
              environment_id: environment.id,
              from_host_id: from.id,
              to_host_id: to.id,
              live_id: live.id,
              deploy_id: deploy_id,
              started_by: by,
              state: "running",
              stage: "start_beside",
              stage_at: DateTime.to_iso8601(now),
              steps: [begun("start_beside", now)],
              data: %{"from" => data_project(environment), "to" => Compose.project_name(environment.repository_id, environment.name), "services" => plan["data_services"]},
              background: plan["background"],
              released: false
            },
            now
          )

        :ok = Store.insert(Move, move)
        :ok = take_over_copies(move, now)
        {_deploy, events} = Deploys.insert_running(environment, live, plan, %{id: deploy_id, started_by: by, move_id: move.id}, now)
        :ok = Deploys.show(environment.id, now)
        {:ok, move, [event("infrastructure.move_started", move, now) | events]}

      {:ok, _another} ->
        refuse("What is there changed since it was read: read it again.")

      refused ->
        refused
    end
  end

  # The data a failed move left to stop on the same host is this move's now, and is not to stop.
  defp take_over_copies(%{environment_id: environment_id, to_host_id: host_id}, now) do
    for %{new_copy: "stopping", to_host_id: ^host_id} = earlier <- Store.where(Move, :environment_id, environment_id) do
      {:ok, _earlier} = Store.update(Move, earlier.id, %{new_copy: nil}, now)
    end

    :ok
  end

  defp data_project(environment), do: get_in(environment, [:adopted_data, "project"]) || Compose.project_name(environment.repository_id, environment.name)

  defp refuse(sentences) when is_list(sentences), do: {:error, {:cannot_move, sentences}}
  defp refuse(sentence), do: refuse([sentence])

  # Reading

  @doc "The move of the environment that runs, or that failed and whose site does not save yet; nil for none. Runs inside a transaction."
  @spec find_unfinished(String.t()) :: move() | nil
  def find_unfinished(environment_id), do: Enum.find(Store.where(Move, :environment_id, environment_id), &unfinished?/1)

  @doc """
  The move of the environment a deploy waits for, nil for none: one whose old site did not come back leaves the
  environment free, since a version a person deploys may be what brings the site back. Runs inside a transaction.
  """
  @spec find_deploy_blocker(String.t()) :: move() | nil
  def find_deploy_blocker(environment_id), do: Enum.find(Store.where(Move, :environment_id, environment_id), &(unfinished?(&1) and Map.get(&1, :not_back) == nil))

  @doc "The last move of the environment, nil for none. Runs inside a transaction."
  @spec last(String.t()) :: move() | nil
  def last(environment_id), do: Move |> Store.where(:environment_id, environment_id) |> List.last()

  @doc "The moves with something left to do, oldest first."
  @spec unfinished() :: [move()]
  def unfinished, do: Store.read(fn -> Enum.filter(Store.all(Move), &unfinished?/1) end)

  @doc "Whether `move` still uses its hosts: it runs, or it failed and gives the old site its writes back."
  @spec unfinished?(move()) :: boolean()
  def unfinished?(move), do: move.state == "running" or move.stage == "undo"

  @doc "The moves that say something of the host `host_id`. Runs inside a transaction."
  @spec on_host(String.t()) :: [move()]
  def on_host(host_id) do
    Enum.filter(Store.all(Move), &((unfinished?(&1) or holds_copy?(&1)) and host_id in [&1.from_host_id, &1.to_host_id]))
  end

  defp holds_copy?(move), do: move.old_copy in ["kept", "removing"] or Map.get(move, :new_copy) == "stopping"

  @doc "Why nothing else is done to the site of `move`. Runs inside a transaction."
  @spec busy_message(move()) :: String.t()
  def busy_message(move), do: "#{site_name(move)} is moving to #{host_name(move.to_host_id)}: wait for it to end."

  # What the hosts are told

  @doc "How the data of each move in `moves` is to be on the host `host_id`: its manifest's `site_data`."
  @spec site_data([move()], String.t()) :: [map()]
  def site_data(moves, host_id) do
    for %{data: %{"services" => [_one | _more] = services} = data} = move <- moves,
        {side, state} = wanted(move, host_id),
        state != nil,
        do: Map.merge(%{"id" => move.id, "project" => data[side], "services" => services, "state" => state}, enforced(side, move))
  end

  # The new version runs on the copy from `check` on: until the site is there for good the host keeps the site's own
  # account from writing, where a read-only setting is one that account could leave.
  defp enforced("to", %{state: "running", stage: stage}) when stage in @proving, do: %{"enforced" => true}
  defp enforced(_side, _move), do: %{}

  defp wanted(%{from_host_id: host_id} = move, host_id), do: {"from", old_state(move)}
  defp wanted(move, _host_id), do: {"to", new_state(move)}

  defp old_state(%{state: "running", stage: stage, saving_off_at: off}) when stage in @saving_off and off != nil, do: "read_only"
  defp old_state(%{state: "running", stage: stage}) when stage in @moved, do: "stopped"
  defp old_state(%{stage: "undo"}), do: "writable"
  defp old_state(%{state: "done", old_copy: "kept"}), do: "stopped"
  defp old_state(%{state: "done", old_copy: "removing"}), do: "removed"
  defp old_state(_starting), do: nil

  defp new_state(%{state: "running", stage: stage}) when stage in @moved, do: "writable"
  defp new_state(%{state: "running"}), do: "read_only"
  defp new_state(%{state: "failed", new_copy: "stopping"} = move), do: if(gone_from_new_host?(move), do: "stopped")
  defp new_state(_ended), do: nil

  # The version that failed is kept up until its address is put back, and its data with it.
  defp gone_from_new_host?(move), do: not match?(%{state: "failed", stage: "undo"}, Store.get(Deploy, move.deploy_id))

  @doc "What `deploy` must not do yet by any of `moves`, for its manifest: `hold`, `idle`."
  @spec deploy_limits([move()], map()) :: map()
  def deploy_limits(moves, %{id: id} = deploy) do
    case Enum.find(moves, &(&1.state == "running" and id in [&1.deploy_id, &1.live_id])) do
      nil -> %{}
      %{deploy_id: ^id} = move -> Map.merge(if(move.released, do: %{}, else: %{"hold" => true}), if(move.stage in @moved, do: %{}, else: idle(move, id)))
      move -> live_limits(move, deploy)
    end
  end

  defp live_limits(move, deploy) do
    cond do
      held?(move) -> %{"idle" => deploy.plan["app"]["project"]["services"]}
      move.stage in @saving_off -> idle(move, deploy.id)
      true -> %{}
    end
  end

  # Whether the old site is stopped: its maintenance page answered, and the site is not on the new host yet.
  defp held?(move), do: move.state == "running" and move.stage in @saving_off and move.saving_off_at != nil and move.data["services"] != []

  @doc """
  The maintenance pages the host `host_id` runs for the sites that move away from it with their data: from the moment
  the site is to stop until it is on the new host, or, when the move failed, until the old site runs again. A site
  with no address has none. Runs inside a transaction.
  """
  @spec maintenance_pages([move()], String.t()) :: [Compose.project()]
  def maintenance_pages(moves, host_id) do
    moves |> Enum.filter(&(&1.from_host_id == host_id and shows_maintenance?(&1))) |> Enum.map(&maintenance_page/1) |> Enum.reject(&is_nil/1)
  end

  @doc """
  The images the host `host_id` pulls ahead: the maintenance page's, from the moment a site with data starts to move
  away from it until it is on the new host, so that the page starts with no pull at the moment the site is to stop.
  """
  @spec pull_ahead([move()], String.t()) :: [String.t()]
  def pull_ahead(moves, host_id) do
    if Enum.any?(moves, &(&1.from_host_id == host_id and &1.state == "running" and &1.stage not in @moved and &1.data["services"] != [])),
      do: [Compose.maintenance_image()],
      else: []
  end

  @doc """
  Whether the address of the environment `environment_id` answers with its maintenance page on purpose: a move put the
  page up on its old host, until the site is on the new host or runs again on the old one. Runs inside a transaction.
  """
  @spec showing_maintenance?(String.t()) :: boolean()
  def showing_maintenance?(environment_id), do: Enum.any?(Store.where(Move, :environment_id, environment_id), &shows_maintenance?/1)

  defp shows_maintenance?(%{data: %{"services" => []}}), do: false
  defp shows_maintenance?(%{state: "running", stage: stage}), do: stage in @saving_off
  defp shows_maintenance?(move), do: move.stage == "undo"

  defp maintenance_page(move) do
    with %{} = live <- Store.get(Deploy, move.live_id),
         [_one | _more] = upstreams <- for(%{plan: %{"public" => %{"upstream" => upstream}}} <- DeployAddresses.each(live), do: upstream),
         %{repository_id: repository_id, name: name} <- Store.get(Environment, move.environment_id),
         do: Compose.maintenance(repository_id, name, upstreams, Map.get(move, :maintenance_restarts) || 0),
         else: (_none -> nil)
  end

  defp idle(%{background: []}, _id), do: %{}
  defp idle(%{background: services}, id), do: %{"idle" => Enum.map(services, &Compose.app_service(&1, id))}

  @doc "What a host's report says of the data of its moves; what does not read is left out."
  @spec read_report(term()) :: [map()]
  def read_report(reports), do: for(%{"id" => id, "state" => state} = report <- List.wrap(reports), is_binary(id), is_binary(state), do: Map.take(report, ~w(id state error enforced)))

  @doc "Wakes the runner when the host `host_id`, which just reported, has a move that waits for it."
  @spec after_report(String.t()) :: :ok
  def after_report(host_id) do
    moves = Store.read(fn -> on_host(host_id) end)
    removing = Enum.filter(moves, &(&1.old_copy == "removing" and &1.from_host_id == host_id))
    for move <- removing, said(move, host_id)["state"] == "removed", do: :ok = removed(move, now())
    stopping = Enum.filter(moves, &(Map.get(&1, :new_copy) == "stopping" and &1.to_host_id == host_id))
    for move <- stopping, said(move, host_id)["state"] == "stopped", do: :ok = keep_new_copy_stopped(move, now())
    if Enum.any?(moves, &unfinished?/1), do: DeployRunner.wake(), else: :ok
  end

  # The new host needs no word of the failed move's data any more: its containers are stopped, its volumes kept.
  defp keep_new_copy_stopped(move, now) do
    {:ok, _move, []} = Store.write(fn -> with({:ok, move} <- Store.update(Move, move.id, %{new_copy: "stopped"}, now), do: {:ok, move, []}) end)
    Deploys.tell(move.to_host_id)
  end

  defp removed(move, now) do
    {:ok, _move, _events} =
      Store.write(fn ->
        {:ok, move} = Store.update(Move, move.id, %{old_copy: "removed"}, now)
        {:ok, move, [event("infrastructure.move_step", move, now)]}
      end)

    Deploys.tell(move.from_host_id)
  end

  # What the host last said of its data in the move, an empty map for nothing.
  defp said(move, host_id) do
    host = Store.read(fn -> Store.get(Host, host_id) end)
    Enum.find((Map.get(host, :last_report) || %{})["site_data"] || [], %{}, &(&1["id"] == move.id))
  end

  # Moving on

  @doc "Does the next thing of the move `id`: `:again` when there is more to do at once, `:wait` when it waits, `:ended` when nothing is left."
  @spec advance(String.t(), DateTime.t()) :: :again | :wait | :ended
  def advance(id, %DateTime{} = now) when is_binary(id) do
    {move, deploy} =
      Store.read(fn ->
        move = Store.get(Move, id)
        {move, Store.get(Deploy, move.deploy_id)}
      end)

    move = keep_page(move, now)

    cond do
      move.stage == "undo" -> undone(move, now)
      move.state != "running" -> :ended
      # One whose version is ready is stopped by the write that would settle it: it is never half.
      move.stopped_by != nil and move.stage not in @moved and deploy.stage != "ready" -> stopped(move, now)
      deploy.state == "failed" -> failed(move, deploy.cause || "The version on the new host failed.", now)
      true -> stage(move.stage, move, deploy, now)
    end
  end

  # The page stands in for the site from the hold on: one its host reads unhealthy, stopped or gone is started again,
  # at most once a minute, and that is said.
  defp keep_page(%{saving_off_at: saving_off_at} = move, now) when is_binary(saving_off_at) do
    {page, host} = Store.read(fn -> {if(shows_maintenance?(move), do: maintenance_page(move)), Store.get(Host, move.from_host_id)} end)
    report = Map.get(host, :last_report) || %{}
    restarted_at = Map.get(move, :maintenance_restarted_at)
    state = page && report["services"]["#{page.name}/maintenance"]

    down? = page != nil and state not in ["healthy", "starting"] and read_since?(report, restarted_at || saving_off_at)
    if down? and rested?(restarted_at, now), do: restart_page(move, host, state, now), else: move
  end

  defp keep_page(move, _now), do: move

  defp rested?(nil, _now), do: true
  defp rested?(restarted_at, now), do: seconds_since(restarted_at, now) >= @page_restart_seconds

  defp restart_page(move, host, state, now) do
    sentence = "The maintenance page on #{host.name} was #{state || "gone"}: Symphony started it again."
    changes = %{maintenance_restarts: (Map.get(move, :maintenance_restarts) || 0) + 1, maintenance_restarted_at: DateTime.to_iso8601(now)}
    :ok = change(move, changes, now, "infrastructure.move_step", %{maintenance_restarted: sentence})
    :ok = Deploys.tell(move.from_host_id)
    Store.read(fn -> Store.get(Move, move.id) end)
  end

  defp stage("start_beside", move, deploy, now) do
    downloaded? = Enum.any?(deploy.steps, &(&1["name"] == "data" and &1["state"] == "done"))

    case {downloaded?, move.data["services"], said(move, move.to_host_id)} do
      {true, [], _none} -> next(move, "check", %{released: true, saving_off_at: nil}, now)
      {true, _services, %{"state" => "read_only"}} -> next(move, "stop_writes", %{}, now)
      {true, _services, %{"state" => "failed", "error" => error}} -> late(move, move.to_host_id, now, "#{host_name(move.to_host_id)} could not start the data: #{error}")
      _not_yet -> :wait
    end
  end

  # The site stops only once its maintenance page answers, so that no visitor ever gets an error.
  defp stage("stop_writes", %{saving_off_at: nil} = move, _deploy, now) do
    case maintenance_answers(move) do
      :ok -> hold(move, now)
      {:error, why} -> late(move, move.from_host_id, now, "#{host_name(move.from_host_id)} could not start the maintenance page: #{why}")
    end
  end

  # The data is copied once the old host says it takes no write and has read every service of the site stopped since
  # saving went off: a read-only data said on a manifest of before (a move of the release before the hold) is not
  # enough.
  defp stage("stop_writes", move, _deploy, now) do
    case {said(move, move.from_host_id), site_stopped?(move)} do
      {%{"state" => "read_only"}, true} -> next(move, "copy", %{}, now)
      {said, _stopped?} -> late(move, move.from_host_id, now, "#{host_name(move.from_host_id)} could not stop the site: #{said["error"] || "it did not answer"}")
    end
  end

  # The copy's end is kept on the move (`copy_ended/4`), so it is read once the copy's process is gone too.
  defp stage("copy", %{copy: copy} = move, _deploy, now) do
    case copy && (copy_end(copy) || DataCopy.standing(copy["id"])) do
      {:going, _bytes} -> :wait
      {:done, %{sent: sent, received: received}} -> compare(move, sent, received, now)
      {:failed, why} -> failed(move, "The data could not be copied: #{why}", now)
      _none_or_ended_with_symphony -> copy(move, now)
    end
  end

  # The version starts once the data is there and its host keeps it from being written, and comes to its address by
  # itself.
  defp stage("check", %{released: false} = move, _deploy, now) do
    case said(move, move.to_host_id) do
      %{"state" => "read_only", "enforced" => true} ->
        :ok = release(move, now)
        :again

      said ->
        host = host_name(move.to_host_id)
        late(move, move.to_host_id, now, "#{host} could not keep its copy of the data read-only: #{said["error"] || "it did not answer"}")
    end
  end

  defp stage("check", move, %{stage: stage}, now) when stage in ["address", "ready"], do: next(move, "switch", %{}, now)
  defp stage("check", _move, _deploy, _now), do: :wait

  defp stage("switch", move, %{stage: "ready"}, now), do: next(move, "check_public", %{}, now)
  defp stage("switch", move, %{address: %{"switched" => true}}, now), do: next(move, "check_public", %{}, now)
  defp stage("switch", _move, _deploy, _now), do: :wait

  defp stage("check_public", move, %{stage: "ready"} = deploy, now), do: settle(move, deploy, now)
  defp stage("check_public", _move, _deploy, _now), do: :wait

  defp stage("allow_writes", move, _deploy, now) do
    if move.data["services"] == [] or said(move, move.to_host_id)["state"] == "writable", do: done(move, now), else: :wait
  end

  # The stage goes on, so no event says anything of it.
  defp release(move, now) do
    {:ok, _move, []} = Store.write(fn -> with({:ok, move} <- Store.update(Move, move.id, %{released: true}, now), do: {:ok, move, []}) end)
    Deploys.tell(move.to_host_id)
  end

  defp site_stopped?(move) do
    {live, host} = Store.read(fn -> {Store.get(Deploy, move.live_id), Store.get(Host, move.from_host_id)} end)
    report = Map.get(host, :last_report) || %{}
    %{"name" => project, "services" => names} = live.plan["app"]["project"]
    read_since?(report, move.saving_off_at) and Enum.all?(names, &(report["services"]["#{project}/#{&1}"] not in ["healthy", "running"]))
  end

  # Whether the old host's maintenance page answers, by what the host read of its services since the stage began; when
  # it does not, the host's own words of the page's project, as its report says them.
  defp maintenance_answers(move) do
    {page, host} = Store.read(fn -> {maintenance_page(move), Store.get(Host, move.from_host_id)} end)
    report = Map.get(host, :last_report) || %{}

    cond do
      page == nil -> :ok
      not read_since?(report, move.stage_at) -> {:error, "it did not answer"}
      true -> answers(report["services"]["#{page.name}/maintenance"], project_error(report, page.name))
    end
  end

  defp answers("healthy", _error), do: :ok
  defp answers(_state, error) when is_binary(error), do: {:error, error}
  defp answers(nil, nil), do: {:error, "it did not start"}
  defp answers(state, nil), do: {:error, "it is #{state}"}

  # What the host's report says of the project `name`: each project the agent could not keep is a line of its error.
  defp project_error(report, name) do
    prefix = name <> ": "
    Enum.find_value(String.split(report["error"] || "", "\n"), &(String.starts_with?(&1, prefix) && String.replace_prefix(&1, prefix, "")))
  end

  defp read_since?(report, at), do: is_binary(report["services_read_at"]) and not DateTime.before?(time(report["services_read_at"]), time(at))

  defp time(at) do
    {:ok, time, _offset} = DateTime.from_iso8601(at)
    time
  end

  defp hold(move, now) do
    :ok = change(move, %{saving_off_at: DateTime.to_iso8601(now)}, now)
    :ok = Deploys.tell(move.from_host_id)
    :again
  end

  defp copy_end(%{"failed" => why}), do: {:failed, why}
  defp copy_end(%{"sent" => sent, "received" => received}), do: {:done, %{sent: sent, received: received}}
  defp copy_end(_going), do: nil

  @typedoc "How a copy ended: what each side read or wrote, or why it failed."
  @type copy_end :: {:done, %{sent: map(), received: map()}} | {:failed, String.t()}

  @doc """
  Keeps on the move `move_id` how its copy `copy_id` ended, as `SymphonyElixir.Infrastructure.DataCopy` says: what each
  side read or wrote, or why it failed. A copy the move no longer waits for changes nothing.
  """
  @spec copy_ended(String.t(), String.t(), copy_end(), DateTime.t()) :: :ok | {:error, term()}
  def copy_ended(move_id, copy_id, standing, now \\ DateTime.utc_now()) do
    with {:ok, _move, _events} <- Store.write(fn -> keep_copy_end(Store.get(Move, move_id), copy_id, copy_outcome(standing), now) end), do: :ok
  end

  defp copy_outcome({:done, %{sent: sent, received: received}}), do: %{"sent" => sent, "received" => received}
  defp copy_outcome({:failed, why}), do: %{"failed" => why}

  defp keep_copy_end(%{id: id, stage: "copy", copy: %{"id" => copy_id} = copy}, copy_id, outcome, now) do
    {:ok, move} = Store.update(Move, id, %{copy: Map.merge(copy, outcome)}, now)
    {:ok, move, []}
  end

  defp keep_copy_end(_gone_or_on, _copy_id, _outcome, _now), do: {:ok, nil, []}

  # A host that does not do what the stage asks within the time it is given fails the move, on what it said since
  # Symphony started: a report from before a downtime of Symphony's is no answer to the stage.
  defp late(move, host_id, now, cause) do
    late? = seconds_since(move.stage_at, now) > @writes_seconds and heard_since_start?(host_id)
    if late?, do: failed(move, cause, now), else: :wait
  end

  defp heard_since_start?(host_id) do
    reported_at = Store.read(fn -> Store.get(Host, host_id) end) |> Map.get(:last_reported_at)
    is_binary(reported_at) and DateTime.after?(time(reported_at), started_at())
  end

  # When this Symphony started: the time its runtime has run, back from now.
  defp started_at do
    {ran_ms, _since_last} = :erlang.statistics(:wall_clock)
    DateTime.add(DateTime.utc_now(), -ran_ms, :millisecond)
  end

  # The copy is kept before it starts: a restart of Symphony ends it, and another takes its place.
  defp copy(move, now) do
    tries = ((move.copy || %{})["tries"] || 0) + 1

    if tries > @most_copies do
      failed(move, "The data could not be copied: Symphony restarted #{@most_copies} times while it was.", now)
    else
      id = Entity.new_id("cpy", now)
      :ok = change(move, %{copy: %{"id" => id, "tries" => tries}}, now)
      %{data: %{"from" => from, "to" => to, "services" => services}} = move
      :ok = DataCopy.start(%{id: id, move_id: move.id, from: %{host_id: move.from_host_id, project: from}, to: %{host_id: move.to_host_id, project: to}, services: services})
      :wait
    end
  end

  defp compare(move, sent, received, now) do
    case Enum.flat_map(move.data["services"], &differences(&1, sent[&1] || %{}, received[&1] || %{})) do
      [] -> next(move, "check", %{copy: Map.merge(move.copy, %{"sent" => sent, "received" => received})}, now)
      different -> failed(move, "The copy is not the same as the data: #{Enum.join(Enum.take(different, 5), ", ")}.", now)
    end
  end

  defp differences(service, %{"sha256" => sum, "counts" => %{} = sent}, %{"sha256" => sum, "counts" => %{} = received}) do
    for name <- Enum.sort(Enum.uniq(Map.keys(sent) ++ Map.keys(received))), sent[name] != received[name], do: "#{service} #{name} has #{received[name] || 0} of #{sent[name] || 0}"
  end

  defp differences(service, _sent, _received), do: ["#{service} came with another SHA-256"]

  # The one write after which the site is on the new host: its version live, its data writable and the old data stopped.
  defp settle(move, deploy, now) do
    {:ok, move, _events} =
      Store.write(fn ->
        if by = Store.get(Move, move.id).stopped_by do
          {:ok, %{move | stopped_by: by}, []}
        else
          changes = %{stage: "allow_writes", stage_at: DateTime.to_iso8601(now), steps: begin_step(move, "allow_writes", now)}
          {:ok, move} = Store.update(Move, move.id, changes, now)
          {:ok, environment} = Store.update(Environment, move.environment_id, %{host_id: move.to_host_id, adopted_data: nil}, now)
          {:ok, _deploy, events} = Deploys.make_live(deploy, environment, %{}, now)
          {:ok, move, [event("infrastructure.move_step", move, now) | events]}
        end
      end)

    tell_both(move)
    if move.stopped_by, do: stopped(move, now), else: :again
  end

  defp stopped(move, now), do: failed(move, "#{move.stopped_by} stopped the move.", now)

  defp done(move, now) do
    at = DateTime.to_iso8601(now)
    data? = move.data["services"] != []

    changes = %{state: "done", stage: nil, finished_at: at, steps: end_step(move, "done", now)}
    changes = if data?, do: Map.merge(changes, %{saving_on_at: at, old_copy: "kept"}), else: changes
    :ok = change(move, changes, now, "infrastructure.move_finished")

    tell_both(move)
    :ended
  end

  defp next(move, stage, changes, now) do
    :ok = change(move, Map.merge(changes, %{stage: stage, stage_at: DateTime.to_iso8601(now), steps: begin_step(move, stage, now)}), now)
    tell_both(move)
    :again
  end

  # `said` is what the event of this change alone says beside the move's state.
  defp change(move, changes, now, type \\ "infrastructure.move_step", said \\ %{}) do
    {:ok, _move, _events} =
      Store.write(fn ->
        {:ok, move} = Store.update(Move, move.id, changes, now)
        :ok = Deploys.show(move.environment_id, now)
        {:ok, move, [event(type, move, now, said)]}
      end)

    :ok
  end

  defp tell_both(move) do
    :ok = Deploys.tell(move.from_host_id)
    :ok = Deploys.tell(move.to_host_id)
  end

  # The ends

  # The old site may save as soon as this is kept: what is on the new host took no write, and never will.
  defp failed(move, cause, now) do
    at = DateTime.to_iso8601(now)
    changes = %{state: "failed", stage: "undo", stage_at: at, cause: cause, steps: end_step(move, "failed", now), finished_at: at}
    # What was copied is stopped on the new host, however long that takes to say so: the undo does not wait for it.
    changes = if move.data["services"] == [], do: changes, else: Map.put(changes, :new_copy, "stopping")
    :ok = change(move, changes, now, "infrastructure.move_finished")

    if move.copy, do: DataCopy.give_up(move.copy["id"], "the move was given up")
    :ok = Deploys.fail_moving(move.deploy_id, cause, now)
    tell_both(move)
    :again
  end

  defp undone(%{saving_off_at: nil} = move, now), do: saves_again(move, nil, now)

  # The old site's data saves first, then its services run, and only then does its maintenance page go: visitors get
  # the page, never an error. A site that does not come back keeps the page, and the move says so once, until it runs
  # or a version a person deploys meanwhile is live in its place.
  defp undone(move, now) do
    {live, host} = Store.read(fn -> {Store.get(Deploy, move.live_id), Store.get(Host, move.from_host_id)} end)
    not_running = not_running(live, host)

    cond do
      said(move, move.from_host_id)["state"] != "writable" -> :wait
      not_running == [] or live.state != "live" -> saves_again(move, DateTime.to_iso8601(now), now)
      Map.get(move, :not_back) != nil or seconds_since(move.stage_at, now) <= @writes_seconds -> :wait
      true -> say_not_back(move, host, not_running, now)
    end
  end

  # The services of the old site its host does not say run, each with what it says of it: while the site was held they
  # were paused, so no reading of before says they run.
  defp not_running(live, host) do
    services = (Map.get(host, :last_report) || %{})["services"] || %{}
    %{"name" => project, "services" => names} = live.plan["app"]["project"]
    for name <- Enum.sort(names), (state = services["#{project}/#{name}"]) not in ["healthy", "running"], do: "#{name} is #{state || "not reported"}"
  end

  defp say_not_back(move, host, not_running, now) do
    sentence = "The site did not come back on #{host.name} within #{div(@writes_seconds, 60)} minutes: #{Enum.join(not_running, ", ")}."
    :ok = change(move, %{not_back: sentence}, now, "infrastructure.move_step", %{not_back: sentence})
    :wait
  end

  defp saves_again(move, at, now) do
    :ok = change(move, %{stage: nil, saving_on_at: at}, now)
    :ok = Deploys.tell(move.from_host_id)
    :ended
  end

  # Steps

  defp titles(from, to, data_services) do
    data? = data_services != []

    for {name, title, true} <- [
          {"start_beside", "Get #{to} ready", true},
          {"stop_writes", "Stop the site and show a maintenance page", data?},
          {"copy", "Copy the data from #{from}", data?},
          {"check", if(data?, do: "Check the copy and start the site on #{to}", else: "Start the site on #{to}"), true},
          {"switch", "Send visitors to #{to}", true},
          {"check_public", "Check that the site answers", true},
          {"allow_writes", if(data?, do: "Allow changes again", else: "Stop the old version"), true}
        ],
        do: {name, title}
  end

  @doc "The steps of `move` as a page shows them, those to come included (as `Deploys.steps/1`). Runs inside a transaction."
  @spec steps(move()) :: [%{String.t() => term()}]
  def steps(%{steps: steps} = move) do
    for {name, title} <- titles(host_name(move.from_host_id), host_name(move.to_host_id), move.data["services"]) do
      case Enum.find(steps, &(&1["name"] == name)) do
        nil -> %{"title" => title, "state" => "pending", "seconds" => nil}
        %{"state" => "running"} -> %{"title" => title, "state" => "current", "seconds" => nil}
        %{"state" => state, "seconds" => seconds} -> %{"title" => title, "state" => state, "seconds" => seconds}
      end
    end
  end

  @typedoc "A move as a page shows it: the hosts' names, its `steps`, why it failed, whether the site saves, for how long it did not (`saving_off_seconds`, once it does again), and what the old host still holds."
  @type view :: %{String.t() => term()}

  @doc "`move` as its environment's page shows it. Runs inside a transaction."
  @spec view(move()) :: view()
  def view(move) do
    off = move.saving_off_at

    %{
      "id" => move.id,
      "state" => move.state,
      "from" => host_name(move.from_host_id),
      "to" => host_name(move.to_host_id),
      "to_host_id" => move.to_host_id,
      "steps" => steps(move),
      "cause" => move.cause,
      "deploy_id" => move.deploy_id,
      "stopping" => move.state == "running" and move.stopped_by != nil,
      "can_stop" => move.state == "running" and move.stage not in @moved and move.stopped_by == nil,
      "saving" => off == nil or move.saving_on_at != nil,
      "saving_off_at" => off,
      "saving_off_seconds" => if(off && move.saving_on_at, do: seconds_between(off, move.saving_on_at)),
      "finished_at" => move.finished_at,
      "old_copy" => move.old_copy
    }
  end

  defp seconds_between(from, to) do
    {:ok, to, _offset} = DateTime.from_iso8601(to)
    seconds_since(from, to)
  end

  defp begun(name, now), do: %{"name" => name, "state" => "running", "started_at" => DateTime.to_iso8601(now), "seconds" => nil}
  defp begin_step(move, name, now), do: end_step(move, "done", now) ++ [begun(name, now)]

  defp end_step(%{steps: steps}, state, now) do
    Enum.map(steps, fn
      %{"state" => "running"} = step -> %{step | "state" => state, "seconds" => seconds_since(step["started_at"], now)}
      step -> step
    end)
  end

  defp seconds_since(at, now) do
    {:ok, at, _offset} = DateTime.from_iso8601(at)
    max(DateTime.diff(now, at), 0)
  end

  defp event(type, move, now, said \\ %{}) do
    environment = Store.get(Environment, move.environment_id)
    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)

    payload =
      Map.reject(
        %{
          move_id: move.id,
          environment_id: environment.id,
          repository_id: environment.repository_id,
          name: environment.name,
          from_host_id: move.from_host_id,
          to_host_id: move.to_host_id,
          to: host_name(move.to_host_id),
          state: move.state,
          stage: move.stage,
          cause: move.cause,
          old_copy: move.old_copy
        }
        |> Map.merge(said),
        fn {_key, value} -> value == nil end
      )

    {:ok, event} = TicketEvents.build(repo_key, issue_id, type, payload, at: now)
    event
  end

  defp site_name(move), do: Environment |> Store.get(move.environment_id) |> name()
  defp name(environment), do: "#{environment.repository_id} #{environment.name}"

  defp host_name(host_id) do
    case Store.read(fn -> Store.get(Host, host_id) end) do
      %{name: name} -> name
      nil -> "a host that is gone"
    end
  end

  defp date(at), do: String.slice(at, 0, 10)
  defp now, do: DateTime.utc_now()
end
