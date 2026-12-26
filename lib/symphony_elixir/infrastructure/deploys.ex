defmodule SymphonyElixir.Infrastructure.Deploys do
  @moduledoc """
  An environment going live, a version at a time. A person presses Deploy (`start/2`); nothing here starts by
  itself. A deploy is started beside the version it replaces, which serves until the public address answers the
  new one, so a failure only takes the new one away.

  `SymphonyElixir.Infrastructure.DeployRunner` moves each running deploy on (`advance/2`), one stage at a time:

  - `tunnel`: the host's Cloudflare tunnel is there and its token kept, so the host runs its connector;
  - `host`: the host's agent pulls, waits for the data, migrates and starts the new version, healthy, and says
    each step in its reports (`after_report/2`);
  - `address`: once the host's connector is connected, what the DNS record is now is kept, the tunnel sends the
    address to the new version and the record points at the tunnel. The version is live once the address, asked from outside, answered it several times in a row: a path only this
    deploy has (`marker_path/1`), which the tunnel itself answers, then the service's health;
  - `undo`: a failure past that point puts the address back as it was, its DNS record too. The deploy has failed, and no other waits for it;
    until the address is back, its version stays up;
  - `stop`: the version is live, and the one before it goes: done once the host says it is gone;
  - `undo_migrations`: last, and only when the person who rolled back asked for it, the host runs the undo scripts of the
    newer migrations, which the newer version, gone by then, could not do without. One that fails is said, and the
    version stays live.

  A version with several web apps has an address for each (`SymphonyElixir.Infrastructure.DeployAddresses`): all are switched,
  then all must answer, and a failure puts every one back.

  Cloudflare may do a write it never answered, and late (`SymphonyElixir.Infrastructure.HostTunnel`). The switch then
  tries again for two minutes before it fails, and no version is taken down, neither the failed one nor
  the one a live one replaces, before the address reads right and no such write can still come. From then on
  `SymphonyElixir.Infrastructure.AddressKeeper` keeps it.

  What is refused after a deploy ended (`trouble`: the way back, an old DNS record, an app by hand to remove) is
  said on it and on its environment, and tried again, less and less often. The adoption of a site runs here too, as a deploy of the
  kind `adopted` (`SymphonyElixir.Infrastructure.Adoption`).

  The version of a site on the host it moves to is a deploy too, and waits in the stage `ready` once its address answers:
  `SymphonyElixir.Infrastructure.EnvironmentMove` makes it live (`make_live/4`) or has it fail (`fail_moving/3`).

  Each stage can be done again: Symphony restarting goes on from the row. One deploy runs on a host at a time, and
  another's refusal names it and what it waits for (`busy_message/1`).
  """

  alias SymphonyElixir.Infrastructure

  alias SymphonyElixir.Infrastructure.{
    AddressKeeper,
    Adoption,
    CommandStream,
    Compose,
    Deploy,
    DeployAddresses,
    DeployPlan,
    DeployRunner,
    Entity,
    Environment,
    EnvironmentMove,
    EnvironmentRevision,
    Host,
    HostManifest,
    HostProjects,
    HostTunnel,
    Reachability,
    Store
  }

  alias SymphonyElixir.Infrastructure.Drivers.Cloudflare
  alias SymphonyElixir.RemoteRuns.Placement
  alias SymphonyElixir.TicketEvents

  # How many times in a row the address must answer the new version, and for how long it may not.
  @answers 3
  @address_seconds 10 * 60
  # How long the switch is tried again while Cloudflare gives no answer.
  @switch_seconds 2 * 60
  # What is refused after a deploy ended is tried again after 5 seconds, then each time after twice as long.
  @retry_seconds 5
  # How often the address is asked from outside while a failed deploy puts it back.
  @ask_seconds 30
  @longest_retry_seconds 5 * 60
  # How long a host may say nothing of a deploy it was given.
  @host_seconds 30 * 60
  # How long the version before may take to go before it is said.
  @stop_seconds 2 * 60
  # How long the host may take to undo migrations before it is said: its own limit on an undo is 30 minutes.
  @undo_seconds 35 * 60
  @output_bytes 8_192
  @step_names ~w(pull data migrate start)
  # The steps past the host that a failure of the address ends.
  @address_steps ~w(address answers)

  @typedoc "A deploy's record."
  @type deploy :: Entity.record()

  @typedoc "Why a deploy was refused: nothing changed."
  @type refusal ::
          {:error,
           {:not_found | :deploy_running | :plan_outdated, String.t()}
           | {:cannot_deploy, [DeployPlan.problem()]}
           | term()}

  # Asking for a deploy

  @doc """
  What deploying `commit` (nil: the newest of the base branch) to the environment would do. It changes nothing.
  `undo_migrations` asks of a rollback to undo the newer migrations too.
  """
  @spec plan(String.t(), String.t() | nil, boolean()) :: {:ok, DeployPlan.t()} | refusal()
  def plan(environment_id, commit \\ nil, undo_migrations \\ false) when is_binary(environment_id) do
    with {:ok, subject} <- read(environment_id),
         do: DeployPlan.build(subject, %{id: Entity.new_id(Deploy.prefix(), now()), commit: commit, undo_migrations: undo_migrations})
  end

  @doc """
  Deploys `commit` (nil: the newest of the base branch) to the environment, started by `by`. The same press
  again answers the deploy that is running; another one on the same host is refused until it ends. With `planned`,
  the `revision_id` and the `live_id` (nil: none was live) of the plan a person read, it is refused when either is
  another by now.
  """
  @spec start(String.t(), %{
          required(:commit) => String.t() | nil,
          required(:by) => String.t() | nil,
          optional(:undo_migrations) => boolean(),
          optional(:planned) => %{optional(:revision_id) => String.t() | nil, optional(:live_id) => String.t() | nil}
        }) :: {:ok, deploy()} | refusal()
  def start(environment_id, %{commit: commit, by: _by} = asked) when is_binary(environment_id) do
    now = now()
    id = Entity.new_id(Deploy.prefix(), now)

    with {:ok, subject} <- read(environment_id),
         {:ok, plan} <- DeployPlan.build(subject, %{id: id, commit: commit, undo_migrations: asked[:undo_migrations] == true}),
         plan = Map.drop(plan, ["commits", "undo_choice"]),
         :ok <- newest_read(plan),
         {:ok, deploy, _events} <- Store.write(fn -> insert(subject, id, plan, Map.put_new(asked, :planned, %{}), now) end),
         :ok <- made_passwords(deploy, subject.environment, plan, now) do
      :ok = DeployRunner.wake()
      {:ok, deploy}
    end
  end

  # Only once the deploy is on record, which no removal starts beside: a password made for an environment being removed
  # would outlive it. One that can't be made ends the deploy with why.
  defp made_passwords(deploy, environment, plan, now) do
    with {:error, reason} <- passwords(environment, plan) do
      failed(%{deploy: deploy, environment: environment, now: now}, Infrastructure.refusal_message(reason))
      {:error, reason}
    end
  end

  # A plan says it is not of the newest commit; a deploy of "the newest" that is another is refused.
  defp newest_read(%{"unread" => nil}), do: :ok
  defp newest_read(%{"unread" => %{"error" => error}}), do: {:error, {:cannot_deploy, [DeployPlan.problem("The newest commit could not be read: #{error}. Name the commit, or try again.")]}}

  defp read(environment_id) do
    Store.read(fn ->
      deploys = of_environment(environment_id)
      environment = Store.get(Environment, environment_id)

      cond do
        environment == nil ->
          {:error, {:not_found, environment_id}}

        Map.get(environment, :removal) ->
          {:error, {:environment_removing, "#{environment.name} is being removed."}}

        reason = busy_with(environment, deploys) ->
          {:error, {:deploy_running, reason}}

        true ->
          {:ok,
           %{
             environment: environment,
             revision: environment.current_revision_id && Store.get(EnvironmentRevision, environment.current_revision_id),
             host: environment.host_id && Store.get(Host, environment.host_id),
             live: live(environment_id),
             deploys: deploys
           }}
      end
    end)
  end

  # What else changes the environment now, in words; nil for nothing.
  defp busy_with(environment, deploys) do
    move = EnvironmentMove.find_deploy_blocker(environment.id)

    cond do
      Enum.any?(deploys, &(&1.kind == "adopted" and &1.state == "running")) -> "The site is being taken over."
      move != nil -> EnvironmentMove.busy_message(move)
      Enum.any?(deploys, &undoing_migrations?/1) -> "The migrations of #{environment.name} are being undone."
      true -> nil
    end
  end

  @doc "Whether the deploy's host is to undo migrations, or may be: nothing else changes the environment meanwhile."
  @spec undoing_migrations?(deploy()) :: boolean()
  def undoing_migrations?(deploy), do: deploy.state == "live" and deploy.stage in ["stop", "undo_migrations"] and deploy.plan["undo"] != nil

  defp live_id(live), do: live && live.id

  @doc "The version of an environment that is live, nil for none. Runs inside a transaction."
  @spec live(String.t()) :: deploy() | nil
  def live(environment_id), do: Deploy |> Store.where(:environment_id, environment_id) |> Enum.filter(&(&1.state == "live")) |> List.last()

  @doc "Makes the passwords the data of `plan` needs, those that are not there yet, or says which Symphony no longer holds."
  @spec passwords(map(), DeployPlan.t()) :: :ok | refusal()
  # They are made once. A database a person started keeps its own, which its adoption brought.
  def passwords(environment, %{"data_project" => nil, "app" => %{data: data}}) when data != nil do
    names = for service <- environment.adopted_data["services"], do: "#{environment.repository_id}/#{environment.name}/#{String.upcase(service)}_PASSWORD"

    case Enum.reject(names, &Infrastructure.application_secret?/1) do
      [] -> :ok
      missing -> {:error, {:cannot_deploy, [DeployPlan.problem("Symphony no longer holds #{Enum.join(missing, " and ")}.")]}}
    end
  end

  def passwords(_environment, %{"data_project" => nil}), do: :ok
  def passwords(_environment, %{"data_project" => project}), do: Infrastructure.generate_passwords(Enum.map(project.secrets, & &1.name))

  # The plan asked Cloudflare and the registry meanwhile: the environment is read again as it is now.
  defp insert(%{environment: environment} = subject, id, plan, asked, now) do
    case Store.get(Environment, environment.id) do
      nil -> {:error, {:not_found, environment.id}}
      %{removal: %{}} -> {:error, {:environment_removing, "#{environment.name} is being removed."}}
      stored -> insert_read(subject, stored, id, plan, asked, now)
    end
  end

  defp insert_read(%{environment: environment, live: live}, stored, id, plan, %{by: by, planned: planned}, now) do
    {commit, revision_id} = {plan["commit"], plan["revision_id"]}
    current = %{revision_id: stored.current_revision_id, live_id: live_id(live(environment.id))}
    outdated? = current != Map.merge(%{revision_id: revision_id, live_id: live_id(live)}, planned)

    case EnvironmentMove.find_deploy_blocker(environment.id) || Enum.find(Store.where(Deploy, :host_id, plan["host_id"]), &(&1.state == "running")) do
      %{to_host_id: _host_id} = move ->
        {:error, {:deploy_running, EnvironmentMove.busy_message(move)}}

      nil when outdated? ->
        {:error, {:plan_outdated, "#{environment.name}'s settings or its live version changed since this plan was read: read the plan again."}}

      nil ->
        {deploy, events} = insert_running(environment, live, plan, %{id: id, started_by: by}, now)
        :ok = show(environment.id, now)
        {:ok, deploy, events}

      %{environment_id: environment_id, commit: ^commit, revision_id: ^revision_id} = same when environment_id == environment.id ->
        {:ok, same, []}

      running ->
        {:error, {:deploy_running, busy_message(running)}}
    end
  end

  @doc "Inserts the deploy of `plan`, which runs from here on, with `attrs` (its `id`, `started_by`, `move_id`). Runs inside a transaction."
  @spec insert_running(map(), deploy() | nil, DeployPlan.t(), map(), DateTime.t()) ::
          {deploy(), [TicketEvents.Event.t()]}
  def insert_running(environment, live, plan, attrs, now) do
    fields = %{
      environment_id: environment.id,
      revision_id: plan["revision_id"],
      host_id: plan["host_id"],
      from_host_id: live && live.host_id,
      kind: "deploy",
      commit: plan["commit"],
      plan: plan,
      state: "running",
      stage: "tunnel",
      stage_at: DateTime.to_iso8601(now),
      steps: [],
      cleanup: []
    }

    deploy = Entity.new(Deploy, Map.merge(fields, attrs), now)
    :ok = Store.insert(Deploy, deploy)
    {deploy, [event("infrastructure.deploy_started", deploy, environment, now)]}
  end

  # Reading

  @doc "The deploys of an environment, oldest first. Runs inside a transaction."
  @spec of_environment(String.t()) :: [deploy()]
  def of_environment(environment_id), do: Store.where(Deploy, :environment_id, environment_id)

  @doc "The deploys with something left to do, oldest first: running, with an address to put back, with a DNS record to remove or a version before it to stop."
  @spec unfinished() :: [deploy()]
  def unfinished, do: Store.read(fn -> Enum.filter(Store.all(Deploy), &(&1.state == "running" or undo?(&1) or cleanup?(&1) or stopping?(&1))) end)

  defp undo?(deploy), do: deploy.state == "failed" and deploy.stage == "undo"

  defp stopping?(deploy), do: deploy.state in ["live", "replaced"] and deploy.stage in ["stop", "undo_migrations"]

  defp cleanup?(deploy), do: deploy.state in ["live", "replaced"] and deploy.cleanup not in [nil, []]

  @doc "The path of the address only the deploy `id` answers."
  @spec marker_path(String.t()) :: String.t()
  def marker_path(id), do: "/.well-known/symphony-deploy/#{id}"

  @doc "Whether the deploy `deploy_id` runs on `host_id` and may still pull its images there."
  @spec pulling?(String.t(), String.t()) :: boolean()
  def pulling?(host_id, deploy_id) do
    match?(%{host_id: ^host_id, state: "running", stage: "host"}, Store.read(fn -> Store.get(Deploy, deploy_id) end))
  end

  # What a host says

  @doc "What a host's report says of its deploys and of the projects Symphony took over; what does not read is left out."
  @spec read_report(term(), term()) :: %{deploys: [map()], adopted: [map()]}
  def read_report(deploys, adopted) do
    %{
      deploys: for(%{"id" => id, "state" => state} = deploy <- List.wrap(deploys), is_binary(id), state in ~w(running started failed), do: read_deploy(deploy)),
      adopted:
        for(%{"project" => project, "state" => state} = report <- List.wrap(adopted), is_binary(project), state in ~w(kept removed failed), do: Map.take(report, ~w(project state error aliases)))
    }
  end

  defp read_deploy(deploy) do
    steps =
      for %{"name" => name, "state" => state} = step <- List.wrap(deploy["steps"]), name in @step_names, state in ~w(running done failed) do
        step |> Map.take(~w(name state started_at)) |> Map.put("seconds", if(is_integer(step["seconds"]), do: step["seconds"]))
      end

    texts = for key <- ~w(error output migration_output), text = deploy[key], is_binary(text), text != "", into: %{}, do: {key, shorten(text)}
    deploy |> Map.take(~w(id state)) |> Map.put("steps", steps) |> Map.merge(texts) |> Map.merge(read_undo(deploy["undo"]))
  end

  defp read_undo(%{"state" => state} = undo) when state in ~w(running done failed) do
    texts = for key <- ~w(error output), text = undo[key], is_binary(text), text != "", into: %{}, do: {key, shorten(text)}
    %{"undo" => Map.merge(texts, %{"state" => state, "seconds" => if(is_integer(undo["seconds"]), do: undo["seconds"])})}
  end

  defp read_undo(_none), do: %{}

  defp shorten(text) when byte_size(text) <= @output_bytes, do: text
  defp shorten(text), do: text |> binary_part(byte_size(text) - @output_bytes, @output_bytes) |> String.replace_invalid("")

  @doc """
  Brings the deploys of the host `host_id` to what its agent just said (`read_report/2`), and wakes the runner.
  An app Symphony took over is done with once the agent removed it. What the agent could not do of a project taken
  over is the trouble of the deploy that stands for it. Each report is also when the host's addresses are looked at
  (`SymphonyElixir.Infrastructure.AddressKeeper`).
  """
  @spec after_report(String.t(), %{deploys: [map()], adopted: [map()]}) :: :ok
  def after_report(host_id, report) do
    :ok = bring_to(host_id, report)
    DeployRunner.keep_addresses(host_id)
  end

  defp bring_to(_host_id, %{deploys: [], adopted: []}), do: :ok

  defp bring_to(host_id, %{deploys: deploys, adopted: adopted}) do
    now = now()

    {:ok, changed, _events} =
      Store.write(fn ->
        own = Store.where(Deploy, :host_id, host_id)
        removed = for %{"project" => project, "state" => "removed"} <- adopted, do: project

        for %{kind: "adopted", state: "replaced"} = deploy <- own,
            deploy.plan["adopted"]["project"] in removed,
            do: {:ok, _deploy} = Store.update(Deploy, deploy.id, %{state: "removed"}, now)

        adoptions = Enum.filter(own, &(&1.kind == "adopted" and &1.state in ["live", "replaced", "removed"]))
        troubled = Enum.flat_map(adoptions, &adopted_trouble(&1, adopted, now))

        events =
          for %{state: "running", stage: "host"} = deploy <- own, said = Enum.find(deploys, &(&1["id"] == deploy.id)), reduce: [] do
            events -> events ++ heard(deploy, said, now)
          end

        {:ok, events != [], troubled ++ events}
      end)

    if changed, do: DeployRunner.wake(), else: :ok
  end

  # The projects of the adoption the host could not keep or remove, in its words.
  defp adopted_trouble(deploy, adopted, now) do
    unfinished = %{
      deploy.plan["adopted"]["project"] => "The old copy of the site could not be removed",
      deploy.plan["adopts"]["data"]["project"] => "The data that was taken over could not be started"
    }

    case for(%{"project" => project} = report <- adopted, is_map_key(unfinished, project), do: report) do
      [] ->
        []

      reports ->
        failed = for %{"state" => "failed"} = report <- reports, do: unfinished_message(unfinished[report["project"]], report["error"] || "the host gave no reason")
        sentences = failed ++ nameless(reports)
        trouble(deploy, if(sentences != [], do: Enum.join(sentences, " ")), now)
    end
  end

  defp nameless(reports) do
    for %{"project" => project, "aliases" => %{} = aliases} <- reports, {name, false} <- aliases do
      "#{project}: #{name} is on the network #{Compose.edge_network()} without its name #{name} there, so Symphony's connector can't reach it. " <>
        "Symphony leaves it, as connecting it again cuts it off for a moment: disconnect it from that network and connect it with --alias #{name}."
    end
  end

  # What is not done yet, why, and that nobody has to do anything: everything that ends here is tried again.
  defp unfinished_message(what, cause), do: "#{what}: #{String.trim_trailing(cause, ".")}."

  # Keeps what is still to be done of `deploy` and was refused, nil for nothing, and shows it. Said once, not at
  # each try. Runs inside a transaction.
  defp trouble(deploy, trouble, now) do
    case Store.get(Deploy, deploy.id) do
      %{trouble: ^trouble} ->
        []

      %{environment_id: environment_id} ->
        {:ok, deploy} = Store.update(Deploy, deploy.id, %{trouble: trouble}, now)
        :ok = show(environment_id, now)
        event = if trouble, do: trouble_event(deploy, Store.get(Environment, environment_id), trouble, now)
        [event || trouble_over_event(deploy, :put_right, now)]
    end
  end

  # What the host said of the deploy, as the deploy keeps it.
  defp told(deploy, said) do
    %{
      steps: Enum.reject(deploy.steps, &(&1["name"] in @step_names)) ++ (said["steps"] || []),
      migration_output: said["migration_output"],
      cause: said["error"],
      output: said["output"]
    }
  end

  defp heard(deploy, said, now) do
    changes = told(deploy, said)

    if Map.take(deploy, Map.keys(changes)) == changes and said["state"] == "running" do
      []
    else
      {:ok, deploy} = Store.update(Deploy, deploy.id, changes, now)
      environment = Store.get(Environment, deploy.environment_id)
      :ok = show(environment.id, now)
      [event("infrastructure.deploy_step", deploy, environment, now)]
    end
  end

  # Moving on

  @doc """
  Does the next thing of the deploy `deploy_id`: `:again` when there is more to do at once, `:soon` when its address
  answered and is asked again in a moment, `:wait` when it waits (for its host, for the address, for Cloudflare to
  answer), `:ended` when nothing is left.
  """
  @spec advance(String.t(), DateTime.t()) :: :again | :soon | :wait | :ended
  def advance(deploy_id, %DateTime{} = now) when is_binary(deploy_id) do
    {deploy, environment, host} =
      Store.read(fn ->
        deploy = Store.get(Deploy, deploy_id)
        {deploy, Store.get(Environment, deploy.environment_id), Store.get(Host, deploy.host_id)}
      end)

    at = %{deploy: deploy, environment: environment, host: host, now: now, began: System.monotonic_time(:second)}

    cond do
      deploy.state == "running" and deploy.kind == "adopted" -> Adoption.carry_out(at)
      deploy.state == "running" -> stage(deploy.stage, at)
      resting?(deploy, now) -> rest(at)
      undo?(deploy) -> undo(at)
      cleanup?(deploy) -> clean_up(at)
      stopping?(deploy) -> stop(at)
      true -> :ended
    end
  end

  defp resting?(%{retry: %{"at" => at}}, now), do: DateTime.before?(now, time(at))
  defp resting?(_deploy, _now), do: false

  defp rest(%{deploy: deploy} = at) do
    if undo?(deploy), do: for(seen <- DeployAddresses.each(deploy), looked_at?(seen), do: ask_live(%{at | deploy: seen}, true))
    :wait
  end

  defp stage("tunnel", %{deploy: %{plan: %{"address" => nil}}} = at), do: to_host(at, [], %{})

  defp stage("tunnel", %{deploy: %{plan: %{"address" => address}}, host: host} = at) do
    with {:ok, input} <- access(address),
         {:ok, tunnel_id} <- tunnel(input, address, at),
         {:ok, token} <- Cloudflare.tunnel_token(input, address["account_id"], tunnel_id),
         {:ok, _secret_id} <- Infrastructure.put_secret("application_secret", HostProjects.tunnel_secret(host.id), token) do
      tunnel = %{"id" => tunnel_id, "account_id" => address["account_id"], "domain_provider_account_id" => address["domain_provider_account_id"]}
      to_host(at, [step("tunnel", "done", at)], %{tunnel: tunnel})
    else
      refused -> failed(at, [step("tunnel", "failed", at)], sentence(refused))
    end
  end

  # Its move makes it live, or has it fail.
  defp stage("ready", _at), do: :wait

  defp stage("host", %{deploy: deploy, host: host, now: now} = at) do
    # The report itself, which the deploy may not have been brought to yet.
    said = Enum.find((host.last_report || %{})["deploys"] || [], &(&1["id"] == deploy.id))
    told = if said, do: told(deploy, said)

    case {said["state"], deploy.plan["address"]} do
      {"failed", _address} -> failed(at, %{told | cause: told.cause || "#{host.name} gave no reason."})
      {"started", nil} -> serve(at, told)
      {"started", _address} -> to_address(at, told |> Map.merge(DeployAddresses.planned(deploy.plan)) |> Map.merge(%{stage: "address", steps: told.steps ++ [running("address", now)]}))
      {_not_ended, _address} -> awaited(at, seconds_since(last_heard(deploy, host, said), now))
    end
  end

  # Every address is switched, then each must answer.
  defp stage("address", %{deploy: deploy} = at) do
    seen = DeployAddresses.each(deploy)

    cond do
      waiting = Enum.find(seen, &(&1.address["switched"] != true)) -> to_switch(%{at | deploy: waiting})
      silent = Enum.find(seen, &(&1.address["answered"] != true)) -> to_answer(%{at | deploy: silent})
      true -> replace(at, HostTunnel.late_write_until(deploy.host_id, at.now))
    end
  end

  defp to_answer(%{deploy: deploy, now: now} = at) do
    address = deploy.address
    answers = address["answers"] + 1

    case answered(address["hostname"], at) do
      :ok when answers >= @answers ->
        move(at, %{address: Map.merge(address, %{"answers" => @answers, "answered" => true})})

      :ok ->
        _moved = move(at, %{address: Map.put(address, "answers", answers)})
        :soon

      {:error, cause} ->
        unanswered(at, "#{address["hostname"]} does not answer the new version: #{cause}.", seconds_since(deploy.stage_at, now))
    end
  end

  # What the address is now is kept before it is changed, so that a failure can put it back whenever it comes.
  defp to_switch(%{deploy: %{address: address} = deploy} = at) do
    case connector(at) do
      {:error, cause} -> unconnected(at, cause, seconds_since(deploy.stage_at, at.now))
      :ok when is_map_key(address, "before") -> switch(at)
      :ok -> look(at)
    end
  end

  # The version it replaces goes with it being live: not while a late write could still send the address there. While
  # that is waited for the address must go on answering.
  defp replace(%{deploy: %{address: address, steps: steps}, now: now} = at, nil),
    do: serve(at, %{address: Map.delete(address, "late_until"), steps: finish("answers", "done", steps, now)})

  defp replace(%{deploy: %{address: address} = deploy, now: now} = at, until) do
    until = DateTime.to_iso8601(until)

    lost =
      Enum.find_value(DeployAddresses.each(deploy), fn seen ->
        case answered(seen.address["hostname"], %{at | deploy: seen}) do
          :ok -> nil
          {:error, cause} -> {seen, cause}
        end
      end)

    case lost do
      nil ->
        if address["late_until"] != until, do: move(at, %{address: Map.put(address, "late_until", until)})
        :wait

      {seen, cause} ->
        unanswered(%{at | deploy: seen}, "#{seen.address["hostname"]} does not answer the new version: #{cause}.", seconds_since(deploy.stage_at, now))
    end
  end

  # The connector counts by what the host reads of it from here on, so it is asked to read at once; so at the switch.
  defp to_address(%{host: host} = at, changes) do
    moved = move(at, changes)
    :ok = tell(host.id)
    moved
  end

  # Nothing is switched to a tunnel nobody is at the other end of. What was looked at may be switched already: by the
  # deploy it was taken over from, or by a switch Symphony's restart cut short.
  defp unconnected(%{deploy: deploy} = at, cause, seconds) when seconds > @address_seconds do
    not_switched(at, "#{deploy.address["hostname"]} was not switched to the new version: #{cause}.")
  end

  defp unconnected(_at, _cause, _seconds), do: :wait

  # Put back when any may be switched: once what it was before is kept.
  defp not_switched(%{deploy: deploy, now: now} = at, cause) do
    changes = undone_next(deploy, cause, now)
    kept? = is_map_key(deploy.address, "before") or Store.read(fn -> Enum.any?(DeployAddresses.each(Store.get(Deploy, deploy.id)), &looked_at?/1) end)
    failed(at, if(kept?, do: changes, else: Map.delete(changes, :stage)))
  end

  defp looked_at?(%{address: address}), do: is_map(address) and is_map_key(address, "before")

  # Whether it was switched is not known: the next try reads what is there.
  defp unanswered_switch(%{deploy: %{address: address}, now: now} = at, sentence) do
    since = address["unanswered_since"] || DateTime.to_iso8601(now)

    if seconds_since(since, now) >= @switch_seconds do
      not_switched(at, sentence)
    else
      _moved = move(at, %{address: Map.put(address, "unanswered_since", since)})
      :wait
    end
  end

  defp look(%{deploy: %{address: address} = deploy, environment: environment, host: host} = at) do
    with {:ok, input} <- access(address),
         {:ok, record} <- HostTunnel.find_environment_record(input, address, environment) do
      {before, targets} =
        case HostTunnel.find_deploy_not_put_back(deploy) do
          %{address: %{"before" => before, "targets" => targets}} -> {before, targets}
          nil -> {record && Map.take(record, ~w(content proxied comment ttl)), []}
        end

      target = HostTunnel.target(host)
      move(at, %{address: address |> Map.delete("unanswered_since") |> Map.merge(%{"before" => before, "target" => target, "targets" => Enum.uniq([target | targets])})})
    else
      {:unanswered, sentence} -> unanswered_switch(at, sentence)
      refused -> not_switched(at, sentence(refused))
    end
  end

  defp switch(%{deploy: deploy, environment: environment, host: host, now: now} = at) do
    with {:ok, input} <- access(deploy.address),
         {:ok, record} <- HostTunnel.switch_to(input, deploy, environment, at) do
      address = Map.merge(deploy.address, %{"switched" => true, "answers" => 0, "record_id" => record.id})
      more? = Enum.any?(DeployAddresses.each(deploy_row(deploy.id)), &(&1.address_slot != deploy.address_slot and &1.address["switched"] != true))
      steps = if more?, do: deploy.steps, else: finish("address", "done", deploy.steps, now) ++ [running("answers", now)]
      _moved = move(at, %{stage_at: DateTime.to_iso8601(now), address: address, steps: steps})
      :ok = tell(host.id)
      if more?, do: :again, else: :wait
    else
      {:unanswered, sentence} -> unanswered_switch(at, sentence)
      refused -> not_switched(at, sentence(refused))
    end
  end

  defp deploy_row(id), do: Store.read(fn -> Store.get(Deploy, id) end)

  defp undone_next(deploy, cause, now), do: %{stage: "undo", cause: cause, steps: fail_address(deploy.steps, now)}

  # Whichever of the address's steps it was at.
  defp fail_address(steps, now) do
    Enum.map(steps, fn
      %{"name" => name, "state" => "running"} = step when name in @address_steps ->
        %{step | "state" => "failed", "seconds" => seconds_since(step["started_at"], now)}

      step ->
        step
    end)
  end

  # What Cloudflare does not take now is tried again: the version that failed is up until the address is back. What the
  # visitors of the live version get meanwhile is asked from outside, never taken from what Cloudflare said.
  # Each of its addresses is.
  defp undo(%{deploy: deploy} = at) do
    tried = for seen <- DeployAddresses.each(deploy), looked_at?(seen), do: put_back(%{at | deploy: seen})

    case Enum.find(tried, &match?({:not_back, _what, _refused, _seen}, &1)) do
      nil ->
        backs = for {:back, seen} <- tried, do: seen
        moved = settled(%{at | deploy: deploy_row(deploy.id)}, %{stage: nil}, "The address is back", "the failed version")
        # Just back, Cloudflare may take a moment to send it there: what it answers then is said as ever.
        for seen <- backs, do: ask_live(%{at | deploy: seen}, moved == :wait and seen.address["back"] == true)
        moved

      {:not_back, what, refused, _seen} ->
        # The next try is kept before the addresses are asked, which may take its time.
        waits = troubled(at, what, refused)
        for tried <- tried, do: ask_live(%{at | deploy: elem(tried, tuple_size(tried) - 1)}, true)
        waits
    end
  end

  defp put_back(%{deploy: deploy, environment: environment} = at) do
    case with({:ok, input} <- access(deploy.address), do: HostTunnel.put_back(input, deploy, environment, at)) do
      {:ok, moved?} ->
        _back = given_back(at, moved?)
        {:back, deploy}

      {:not_back, failure, true} ->
        {:not_back, not_back(taken_away(deploy, at.now)), failure, deploy}

      {:not_back, failure, false} ->
        {:not_back, not_back(deploy), failure, deploy}

      refused ->
        {:not_back, not_back(deploy), refused, deploy}
    end
  end

  # One that was read as back, and can't be read now, is not said to be elsewhere.
  defp not_back(%{address: %{"back" => true}}), do: "The address is back, and can't be checked again"
  defp not_back(_deploy), do: "The address is not put back yet"

  # Away again, it is asked at once.
  defp taken_away(%{address: %{"back" => true} = address} = deploy, now), do: save_address(deploy, Map.drop(address, ["back", "asked_at"]), now)
  defp taken_away(deploy, _now), do: deploy

  defp given_back(%{deploy: %{address: %{"back" => true}}} = at, false), do: at

  # An address the failed deploy had not come to change was never away, and one a later deploy has is that one's.
  defp given_back(%{deploy: %{address: address} = deploy, now: now} = at, moved?) do
    put_back? = (moved? or address["switched"] == true) and not HostTunnel.taken?(deploy)
    events = &if put_back?, do: [trouble_over_event(&1, :address_put_back, now)], else: []
    %{at | deploy: save_address(deploy, Map.put(address, "back", true), now, events)}
  end

  defp save_address(deploy, address, now, events \\ fn _deploy -> [] end) do
    {:ok, deploy, _events} =
      Store.write(fn ->
        {:ok, _row} = update(deploy, %{address: address}, now)
        {:ok, %{deploy | address: address}, events.(deploy)}
      end)

    deploy
  end

  # Changes the row of `deploy`, which may be as one of its addresses sees it. Runs inside a transaction.
  defp update(deploy, changes, now), do: Store.update(Deploy, deploy.id, DeployAddresses.changes(Store.get(Deploy, deploy.id), deploy, changes), now)

  # Asks the version that is live at the address the deploy came to switch, if one is. While the deploy waits that is
  # not at each step: `at_once?` is then how the answer is said.
  defp ask_live(%{deploy: %{id: id, address_slot: slot}, environment: environment, now: now}, at_once?) do
    {%{address: address} = deploy, live} =
      Store.read(fn ->
        deploy = Enum.find(DeployAddresses.each(Store.get(Deploy, id)), &(&1.address_slot == slot))
        others = environment.id |> of_environment() |> Enum.flat_map(&DeployAddresses.each/1)
        {deploy, Enum.find(others, &(&1.state == "live" and &1.address["hostname"] == deploy.address["hostname"]))}
      end)

    if live == nil or (at_once? and asked_just_now?(address, now)) do
      :ok
    else
      save_address(deploy, Map.put(address, "asked_at", DateTime.to_iso8601(now)), now)
      AddressKeeper.ask(live, environment, now, at_once?)
    end
  end

  defp asked_just_now?(%{"asked_at" => at}, now), do: seconds_since(at, now) < @ask_seconds
  defp asked_just_now?(_never, _now), do: false

  defp in_place({:changed, _changes}), do: :ok
  defp in_place({:undone, sentence, _changes}), do: {:refused, sentence}
  defp in_place(kept_or_failure), do: kept_or_failure

  # Nothing is left to do, and the version that stayed for it goes; not while a write Cloudflare never answered may
  # still be done: until then the address is read again, and put right.
  defp settled(%{deploy: deploy, now: now} = at, changes, done, version) do
    case HostTunnel.late_write_until(deploy.host_id, now) do
      nil ->
        settled(at, changes)
        :ok = tell(deploy.host_id)
        :ended

      until ->
        kept = "Symphony keeps #{version} up until #{Calendar.strftime(until, "%H:%M")} UTC"
        sentence = "#{done}. Cloudflare gave no answer to a change of it, and may still make it: #{kept}."

        {:ok, _deploy, _events} =
          Store.write(fn ->
            {:ok, deploy} = Store.update(Deploy, deploy.id, %{retry: nil}, now)
            {:ok, deploy, trouble(deploy, sentence, now)}
          end)

        :wait
    end
  end

  defp settled(%{deploy: deploy, now: now}, changes) do
    {:ok, _deploy, _events} =
      Store.write(fn ->
        {:ok, deploy} = Store.update(Deploy, deploy.id, Map.put(changes, :retry, nil), now)
        {:ok, deploy, trouble(deploy, nil, now)}
      end)
  end

  defp troubled(%{deploy: deploy, now: now}, what, refused) do
    tries = (deploy.retry || %{"tries" => 0})["tries"] + 1
    seconds = min(@retry_seconds * 2 ** min(tries - 1, 10), @longest_retry_seconds)
    retry = %{"tries" => tries, "at" => now |> DateTime.add(seconds) |> DateTime.to_iso8601()}

    {:ok, _deploy, _events} =
      Store.write(fn ->
        {:ok, deploy} = Store.update(Deploy, deploy.id, %{retry: retry}, now)
        {:ok, deploy, trouble(deploy, unfinished_message(what, sentence(refused)), now)}
      end)

    :wait
  end

  defp sentence({kind, sentence}) when kind in [:refused, :unanswered], do: sentence
  defp sentence({:error, reason}), do: Infrastructure.refusal_message(reason)

  defp unanswered(%{deploy: deploy, now: now} = at, cause, seconds) when seconds > @address_seconds, do: failed(at, undone_next(deploy, cause, now))

  # The answers count in a row. What another write put at Cloudflare since the switch is one reason there is none.
  defp unanswered(%{deploy: %{address: address}} = at, _cause, _seconds) do
    if address["answers"] > 0, do: move(at, %{address: address |> Map.drop(["late_until", "answered"]) |> Map.put("answers", 0)})
    :ok = AddressKeeper.keep_switched(at)
    :wait
  end

  # The tunnel has the host's id in its name, as hosts may share a name. That Symphony is about to make it is
  # kept first: one found by that name with nothing kept is someone else's, and one whose making was cut short
  # before Cloudflare's answer is the host's.
  defp tunnel(input, %{"account_id" => account_id, "domain_provider_account_id" => domain_account_id}, %{host: host, now: now}) do
    name = "symphony-host-#{host.id}"
    making = %{"making" => name, "account_id" => account_id, "domain_provider_account_id" => domain_account_id}

    with nil <- HostProjects.tunnel(host),
         :ok <- if(match?(%{"making" => ^name, "account_id" => ^account_id}, host.tunnel), do: :ok, else: unused(input, account_id, name)),
         :ok <- update_host(host.id, %{tunnel: making}, now),
         {:ok, %{id: id}} <- Cloudflare.ensure_tunnel(input, account_id, name) do
      {:ok, id}
    else
      %{"id" => id} -> {:ok, id}
      refused -> refused
    end
  end

  defp update_host(host_id, changes, now) do
    {:ok, _host, []} =
      Store.write(fn ->
        {:ok, host} = Store.update(Host, host_id, changes, now)
        {:ok, host, []}
      end)

    :ok
  end

  defp unused(input, account_id, name) do
    case Cloudflare.find_tunnel(input, account_id, name) do
      {:ok, nil} -> :ok
      {:ok, _id} -> {:refused, "Cloudflare has a tunnel named #{name} that Symphony has no record of making: delete it or rename it."}
      refused -> refused
    end
  end

  defp access(address), do: Infrastructure.domain_account_access(address["domain_provider_account_id"])

  defp to_host(%{deploy: deploy, host: host} = at, steps, host_changes) do
    :ok = update_host(host.id, host_changes, at.now)
    moved = move(at, %{stage: "host", steps: deploy.steps ++ steps})
    :ok = tell(host.id)
    moved
  end

  defp awaited(%{host: host} = at, seconds) when seconds > @host_seconds,
    do: failed(at, "#{host.name} has not answered for #{div(@host_seconds, 60)} minutes.")

  defp awaited(_at, _seconds), do: :wait

  defp last_heard(deploy, host, said), do: if(said, do: Enum.max([deploy.stage_at, host.last_reported_at]), else: deploy.stage_at)

  # Asked as anyone would: over public DNS, through Cloudflare. The marker is the tunnel's own answer, so the
  # health after it is the new version's. The connector that carried them must be Symphony's own: a person's, of
  # a site taken over, answers too, and goes once the deploy is live.
  defp answered(hostname, %{deploy: deploy} = at) do
    with :ok <- connector(at),
         {:ok, 204} <- Reachability.status(hostname, marker_path(deploy.id)),
         {:ok, status} when status in 200..299 <- Reachability.status(hostname, deploy.plan["public"]["health_path"]) do
      :ok
    else
      {:ok, status} -> {:error, "it answered #{status}"}
      {:error, <<first::binary-size(1), rest::binary>>} -> {:error, String.downcase(first) <> rest}
    end
  end

  # Whether Symphony's own connector on the host is connected to Cloudflare, by what the host read of it since the
  # deploy came to the address, or switched it: what was read before says nothing of now, nor does a silent host.
  defp connector(%{deploy: deploy, host: host, now: now}) do
    report = host.last_report || %{}
    read_at = report["services_read_at"]

    cond do
      seconds_since(host.last_reported_at, now) > Placement.silent_after_seconds() -> {:error, "#{host.name} does not answer"}
      read_at == nil or DateTime.before?(time(read_at), time(deploy.stage_at)) -> {:error, "#{host.name} has not said how its connector to Cloudflare is"}
      report["services"][Compose.connector()] != "healthy" -> {:error, "the connector on #{host.name} has no connection to Cloudflare"}
      true -> :ok
    end
  end

  # The old address goes only now that the new one answers, and the old version with it. What Cloudflare does not take
  # is tried again.
  defp clean_up(%{deploy: deploy, environment: environment} = at) do
    with :ok <- Enum.reduce_while(deploy.cleanup, :ok, &removed(&1, environment, at, &2)),
         {:ok, input} <- access(hd(deploy.cleanup)),
         :ok <- in_place(HostTunnel.keep_rules(input, at)) do
      ended = settled(at, %{cleanup: [], stage_at: DateTime.to_iso8601(at.now)}, "The old address is removed", "the old version")
      if ended == :ended and stopping?(deploy), do: :again, else: ended
    else
      refused -> troubled(at, "The old address is not removed yet", refused)
    end
  end

  defp removed(address, environment, at, :ok) do
    removed =
      with {:ok, input} <- access(address) do
        in_place(HostTunnel.remove_record(input, address, environment, at))
      end

    case removed do
      :ok -> {:cont, :ok}
      refused -> {:halt, refused}
    end
  end

  # After it is live

  # The version before has gone once the host runs a manifest without it and nothing of it is left there. One that
  # another deploy replaced meanwhile has nothing to wait for.
  defp stop(%{deploy: %{state: "replaced"} = deploy, now: now}) do
    {:ok, _deploy, _events} = Store.write(fn -> with({:ok, deploy} <- Store.update(Deploy, deploy.id, %{stage: nil}, now), do: {:ok, deploy, []}) end)
    :ended
  end

  defp stop(%{deploy: %{stage: "stop"} = deploy, now: now} = at) do
    waited = seconds_since(deploy.stage_at, now)

    cond do
      stopped?(at) and deploy.plan["undo"] != nil -> rested(at, %{stage: "undo_migrations", steps: finish("stop", "done", deploy.steps, now) ++ [running("undo", now)]})
      stopped?(at) -> rested(at, %{stage: nil, steps: finish("stop", "done", deploy.steps, now)})
      waited > @stop_seconds -> late_stop(at)
      true -> :wait
    end
  end

  defp stop(%{deploy: %{stage: "undo_migrations", plan: %{"undo" => %{"files" => files}}} = deploy, host: host, now: now} = at) do
    said = Enum.find((host.last_report || %{})["deploys"] || [], &(&1["id"] == deploy.id))["undo"]

    case said["state"] do
      "done" ->
        rested(at, %{stage: nil, steps: finish("undo", "done", deploy.steps, now)})

      "failed" ->
        cause = String.trim_trailing(said["error"] || "#{host.name} gave no reason", ".")
        rested(at, %{stage: nil, steps: finish("undo", "failed", deploy.steps, now), output: said["output"]}, not_undone(files, cause))

      _running ->
        if seconds_since(deploy.stage_at, now) > @undo_seconds, do: late(at, "#{host.name} has not undone the migrations.")
        :wait
    end
  end

  defp not_undone(files, cause), do: "#{Enum.join(files, ", ")} #{if match?([_one], files), do: "was", else: "were"} not undone: #{cause}."

  @doc """
  Ends, as not undone, the undo of migrations of the environment's live version that its host did not carry out in time
  (`undo_late`: the version before stopped, the undo was sent and is late), so that deploys and a removal go on. The host is told no more to run it.
  """
  @spec end_undo(String.t(), String.t() | nil) :: {:ok, deploy()} | refusal()
  def end_undo(environment_id, by) when is_binary(environment_id) do
    now = now()

    Store.write(fn ->
      with %{} = environment <- Store.get(Environment, environment_id) || {:error, {:not_found, environment_id}},
           %{} = deploy <- Enum.find(of_environment(environment_id), &undo_late?/1) || {:error, {:no_undo_to_end, "There is no undo to end."}} do
        host = Store.get(Host, deploy.host_id)
        cause = "#{(host || %{name: "its host"}).name} did not answer, and #{by || "a person"} ended it"
        steps = finish("undo", "failed", finish("stop", "done", deploy.steps, now), now)
        {:ok, deploy} = Store.update(Deploy, deploy.id, %{stage: nil, steps: steps}, now)
        events = trouble(deploy, not_undone(deploy.plan["undo"]["files"], cause), now)
        :ok = show(environment.id, now)
        {:ok, Store.get(Deploy, deploy.id), [event("infrastructure.deploy_step", deploy, environment, now) | events]}
      end
    end)
    |> case do
      {:ok, deploy, _events} ->
        :ok = tell(deploy.host_id)
        {:ok, deploy}

      error ->
        error
    end
  end

  @doc "Whether the deploy's undo of migrations is late: its host has not carried it out, and a person may end it."
  @spec undo_late?(deploy()) :: boolean()
  def undo_late?(deploy), do: deploy.state == "live" and deploy.stage == "undo_migrations" and deploy.plan["undo"] != nil and is_binary(deploy.trouble)

  defp late_stop(%{host: host} = at), do: late(at, "#{host.name} has not stopped the version before yet.")

  defp late(%{deploy: deploy, now: now}, sentence) do
    {:ok, _deploy, _events} = Store.write(fn -> {:ok, deploy, trouble(deploy, sentence, now)} end)
    :wait
  end

  defp stopped?(%{deploy: deploy, host: host}) do
    report = host.last_report || %{}

    Store.read(fn ->
      old = for %{kind: "deploy", state: "replaced"} = replaced <- of_environment(deploy.environment_id), replaced.host_id == host.id, do: project_name(replaced.plan)
      run = projects_run(report["host_manifest_id"])
      left = projects_left(report, old)
      run != nil and Enum.all?(old, &(&1 not in run and &1 not in left))
    end)
  end

  defp project_name(plan), do: plan["app"]["project"]["name"]

  # The deploys' projects that the manifest `id` has; nil for no such manifest.
  defp projects_run(id) do
    case id && Store.get(HostManifest, id) do
      nil -> nil
      manifest -> Enum.map(manifest.deploys || [], & &1["project"]["name"])
    end
  end

  # An agent from before it said what is stopping has stopped it when its pass ended well.
  defp projects_left(%{"stopping" => left}, _old) when is_list(left), do: left
  defp projects_left(%{"status" => "live"}, _old), do: []
  defp projects_left(_report, old), do: old

  # Moves a live deploy on past `stop`; `trouble` is what could not be done.
  defp rested(%{deploy: deploy, environment: environment, now: now}, changes, trouble \\ nil) do
    changes = if changes[:stage], do: Map.put(changes, :stage_at, DateTime.to_iso8601(now)), else: changes

    {:ok, _deploy, _events} =
      Store.write(fn ->
        {:ok, deploy} = Store.update(Deploy, deploy.id, changes, now)
        :ok = show(environment.id, now)
        {:ok, deploy, [event("infrastructure.deploy_step", deploy, environment, now) | trouble(deploy, trouble, now)]}
      end)

    if changes[:stage], do: tell(deploy.host_id)
    if changes[:stage], do: :again, else: :ended
  end

  # The ends

  defp serve(%{deploy: deploy} = at, changes), do: if(moving?(deploy), do: ready(at, changes), else: live(at, changes))

  defp moving?(deploy), do: is_binary(Map.get(deploy, :move_id))

  defp ready(at, changes) do
    _moved = move(at, Map.put(changes, :stage, "ready"))
    :ok = DeployRunner.wake()
    :wait
  end

  @doc """
  Has the deploy `deploy_id` of a site that moves fail, for `cause`: its addresses go back first when any may be switched.
  One that ended by itself stays as it is.
  """
  @spec fail_moving(String.t(), String.t(), DateTime.t()) :: :ok
  def fail_moving(deploy_id, cause, now) do
    {deploy, environment} =
      Store.read(fn ->
        deploy = Store.get(Deploy, deploy_id)
        {deploy, Store.get(Environment, deploy.environment_id)}
      end)

    at = %{deploy: deploy, environment: environment, now: now}

    _failed =
      cond do
        deploy.state != "running" -> :ended
        deploy.stage in ["address", "ready"] and deploy.address != nil -> not_switched(at, cause)
        true -> failed(at, cause)
      end

    :ok
  end

  defp live(%{deploy: deploy, environment: environment, now: now}, changes) do
    {:ok, deploy, _events} = Store.write(fn -> make_live(deploy, environment, changes, now) end)
    :ok = tell(deploy.host_id)
    if cleanup?(deploy) or stopping?(deploy), do: :again, else: :ended
  end

  @doc "Makes `deploy` the version that is live, with `changes`, and the one before it replaced. Runs inside a transaction."
  @spec make_live(deploy(), map(), map(), DateTime.t()) :: {:ok, deploy(), [TicketEvents.Event.t()]}
  def make_live(deploy, environment, changes, now) do
    before = Enum.filter(of_environment(environment.id), &(&1.state == "live"))
    for old <- before, do: {:ok, _old} = Store.update(Deploy, old.id, replaced(old), now)
    hostnames = DeployAddresses.hostnames(deploy)

    left =
      for old <- before,
          %{address: %{"record_id" => id} = address} when is_binary(id) <- DeployAddresses.each(old),
          address["hostname"] not in hostnames do
        Map.put(address, "deploy_id", old.id)
      end

    at = DateTime.to_iso8601(now)
    steps = changes[:steps] || deploy.steps
    # A project a person started is stopped by what took it over, which says its own trouble, and the version a site
    # left on its old host by its move.
    stops? = not moving?(deploy) and Enum.any?(before, &(&1.kind == "deploy"))
    steps = if stops?, do: steps ++ [running("stop", now)], else: steps
    live = %{state: "live", stage: if(stops?, do: "stop"), stage_at: at, finished_at: at}
    ended = Map.merge(live, %{steps: steps, cause: nil, output: nil, cleanup: left})
    {:ok, deploy} = Store.update(Deploy, deploy.id, Map.merge(changes, ended), now)
    {:ok, environment} = Store.update(Environment, environment.id, %{applied_revision_id: deploy.revision_id}, now)
    :ok = show(environment.id, now)
    {:ok, deploy, [event("infrastructure.deploy_finished", deploy, environment, now)]}
  end

  # What a version could not undo or stop is over with the next one live.
  defp replaced(%{kind: "deploy"}), do: %{state: "replaced", trouble: nil}
  defp replaced(_by_hand), do: %{state: "replaced"}

  defp failed(at, steps, cause), do: failed(at, %{steps: steps, cause: cause})
  defp failed(at, cause) when is_binary(cause), do: failed(at, %{cause: cause})

  # With the stage `undo` in `changes` the address is put back next, and only then is the version taken down.
  defp failed(%{deploy: deploy, environment: environment, now: now}, changes) do
    {:ok, deploy, _events} =
      Store.write(fn ->
        {:ok, deploy} = update(deploy, Map.merge(%{state: "failed", stage: nil, finished_at: DateTime.to_iso8601(now)}, changes), now)
        :ok = show(environment.id, now)
        {:ok, deploy, [event("infrastructure.deploy_finished", deploy, environment, now)]}
      end)

    :ok = tell(deploy.host_id)
    if undo?(deploy), do: :again, else: :ended
  end

  defp move(%{deploy: deploy, environment: environment, now: now}, changes) do
    changes = if changes[:stage], do: Map.put(changes, :stage_at, DateTime.to_iso8601(now)), else: changes

    {:ok, _deploy, _events} =
      Store.write(fn ->
        {:ok, moved} = update(deploy, changes, now)
        :ok = show(environment.id, now)
        {:ok, moved, if(changes[:stage], do: [event("infrastructure.deploy_step", moved, environment, now)], else: [])}
      end)

    :again
  end

  @doc "Has the host's agent make a pass at once; one that is away makes it when it is back."
  @spec tell(String.t()) :: :ok
  def tell(host_id) do
    {:ok, _id} = CommandStream.send(host_id, %{type: "environments.changed", host_id: host_id})
    :ok
  end

  # Steps

  defp running(name, now), do: %{"name" => name, "state" => "running", "started_at" => DateTime.to_iso8601(now), "seconds" => nil}
  defp step(name, state, %{deploy: deploy, now: now}), do: %{"name" => name, "state" => state, "started_at" => deploy.stage_at, "seconds" => seconds_since(deploy.stage_at, now)}

  defp finish(name, state, steps, now) do
    Enum.map(steps, fn
      %{"name" => ^name} = step -> %{step | "state" => state, "seconds" => seconds_since(step["started_at"], now)}
      step -> step
    end)
  end

  defp seconds_since(at, now), do: max(DateTime.diff(now, time(at)), 0)

  defp time(at) do
    {:ok, at, _offset} = DateTime.from_iso8601(at)
    at
  end

  @doc """
  The steps of a deploy as a page shows them, those to come included: each one's `title`, its `state` (`done`,
  `current`, `failed` or `pending`) and its `seconds` once it ended. What a deploy has nothing to do of is left out: the
  data that runs already, and a database with no migration to run.
  """
  @spec steps(deploy()) :: [%{String.t() => term()}]
  def steps(%{plan: plan, steps: steps} = deploy) do
    first? = deploy.from_host_id == nil
    ended? = ended?(deploy)

    {rows, _current?} =
      Enum.map_reduce(expected(deploy, first?), ended?, fn name, current? ->
        title = title(name, plan, first?)

        case Enum.find(steps, &(&1["name"] == name)) do
          %{"state" => "done", "seconds" => seconds} -> {row(title, "done", seconds), current?}
          %{"state" => "failed", "seconds" => seconds} -> {row(title, "failed", seconds), true}
          # One from before there was this step went live without it.
          _not_ended when ended? and deploy.state in ["live", "replaced"] -> {row(title, "done", nil), true}
          _not_ended when current? -> {row(title, "pending", nil), true}
          _not_ended -> {row(current_title(name, title, deploy), "current", nil), true}
        end
      end)

    rows
  end

  defp current_title("answers", title, deploy), do: Enum.join([title | List.wrap(waits(deploy))], ". ")
  defp current_title(_name, title, _deploy), do: title

  # Whether nothing more comes: a step failed, or the version is live with nothing left to do.
  defp ended?(%{state: state, stage: nil}) when state in ["live", "replaced"], do: true
  defp ended?(%{steps: steps}), do: Enum.any?(steps, &(&1["state"] == "failed"))

  defp expected(%{plan: plan, steps: steps} = deploy, first?) do
    address? = plan["address"] != nil
    failed = for %{"state" => "failed", "name" => name} <- steps, do: name
    data? = get_in(plan, ["app", "data"]) != nil
    migrates? = plan["migration"] != nil and plan["migrations"] != []

    names = [
      {"tunnel", address? and first?},
      {"pull", true},
      {"data", data? and (first? or started_data(plan, first?) != [])},
      {"migrate", migrates?},
      {"start", true},
      {"address", address?},
      {"answers", address?},
      {"stop", deploy.kind == "deploy" and not first?},
      {"undo", plan["undo"] != nil}
    ]

    for {name, shown?} <- names, shown? or name in failed, do: name
  end

  # The data services a deploy starts: the environment's first every one, a later one those its version adds.
  defp started_data(plan, true), do: plan["data_services"]
  defp started_data(plan, false), do: for(%{"what" => name, "from" => nil} <- plan["changes"] || [], name in plan["data_services"], do: name)

  defp title("tunnel", _plan, _first?), do: "Make the host reachable"
  defp title("pull", _plan, _first?), do: "Download the version"

  defp title("data", plan, first?) do
    # One that adds none is shown only when it failed there: on all of them.
    started = with [] <- started_data(plan, first?), do: plan["data_services"]
    "Start #{listed(started)}"
  end

  defp title("migrate", _plan, _first?), do: "Update the database"
  defp title("start", plan, true), do: "Start #{listed(plan["services"])}"
  defp title("start", _plan, false), do: "Start it beside the live one"
  defp title("address", _plan, true), do: "Connect the address"
  defp title("address", _plan, false), do: "Send visitors to it"
  defp title("answers", _plan, _first?), do: "Answers from outside"
  defp title("stop", _plan, _first?), do: "Stop the old version"
  defp title("undo", _plan, _first?), do: "Undo the migrations"

  defp listed([]), do: "the data"
  defp listed([name]), do: name
  defp listed(names), do: Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)

  # What the deploy waits for with its address answering, as the version before may still be sent it.
  defp waits(%{address: %{"late_until" => until}}) do
    "Cloudflare gave no answer to a change of the address, and may still make it: the version before stays up until #{Calendar.strftime(time(until), "%H:%M")} UTC"
  end

  defp waits(_deploy), do: nil

  @doc "Why nothing else is deployed on the host of `deploy`, which runs: the site it is of, and what it waits for."
  @spec busy_message(deploy()) :: String.t()
  def busy_message(%{environment_id: environment_id} = deploy) do
    environment = Store.get(Environment, environment_id)
    Enum.join(["#{environment.repository_id} #{environment.name} is being deployed on this host." | for(sentence <- List.wrap(waits(deploy)), do: sentence <> ".")], " ")
  end

  defp row(title, state, seconds), do: %{"title" => title, "state" => state, "seconds" => seconds}

  @doc "Brings the environment's own row, which its page reads, to where its last deploy stands and what is refused of any. Runs inside a transaction."
  @spec show(String.t(), DateTime.t()) :: :ok
  def show(environment_id, now) do
    deploys = of_environment(environment_id)
    standing = Enum.find(deploys, List.last(deploys), &(&1.state == "live"))
    refused = for %{trouble: trouble} when is_binary(trouble) <- deploys, do: trouble
    trouble = refused ++ AddressKeeper.sentences(standing)
    last = List.last(deploys)
    changes = shown_move(EnvironmentMove.last(environment_id), last, trouble) || shown(last, trouble)
    {:ok, _environment} = Store.update(Environment, environment_id, changes, now)
    :ok
  end

  # A move is what is shown while it runs, and once it failed until the next deploy or move.
  defp shown_move(%{state: "running"} = move, _last, _trouble), do: %{status: "applying", steps: EnvironmentMove.steps(move), cause: nil}

  defp shown_move(%{state: "failed", deploy_id: id} = move, %{id: id}, trouble),
    do: %{status: "failed", steps: EnvironmentMove.steps(move), cause: Enum.join([move.cause | trouble], " ")}

  defp shown_move(_none_or_over, _last, _trouble), do: nil

  # What the environment's row says of its last deploy, and of what is refused.
  defp shown(%{state: "running", kind: "adopted"}, _trouble), do: %{status: "applying", steps: nil, cause: nil}
  defp shown(%{state: "running"} = deploy, _trouble), do: %{status: "applying", steps: steps(deploy), cause: nil}

  defp shown(%{state: "failed"} = deploy, trouble) do
    %{status: "failed", steps: if(deploy.kind == "deploy", do: steps(deploy)), cause: Enum.join([deploy.cause | trouble], " ")}
  end

  defp shown(%{state: "live", stage: stage} = deploy, []) when stage in ["stop", "undo_migrations"] do
    %{status: "applying", steps: steps(deploy), cause: nil}
  end

  # An undo the host is late with goes on, said with why: a person may end it.
  defp shown(%{state: "live", stage: stage, plan: %{"undo" => %{}}} = deploy, trouble) when stage in ["stop", "undo_migrations"] do
    %{status: "applying", steps: steps(deploy), cause: Enum.join(trouble, " ")}
  end

  defp shown(_live, []), do: %{status: "live", steps: nil, cause: nil}
  defp shown(_live, trouble), do: %{status: "live", steps: nil, cause: Enum.join(trouble, " ")}

  @doc "The event of `trouble`, what is wrong with `deploy` or its address, for the infrastructure stream."
  @spec trouble_event(deploy(), map(), String.t(), DateTime.t()) :: TicketEvents.Event.t()
  def trouble_event(deploy, environment, trouble, now), do: event("infrastructure.deploy_trouble", deploy, environment, now, %{deploy_state: deploy.state, cause: trouble})

  @doc """
  The event of something that was said of `deploy` or its address being no more, at which the page reads again:
  `:address_put_back` as a failed deploy's is, `:put_right`, said only when nothing else is wrong with the
  environment, or `:changed`. Runs inside a transaction, after `show/2`.
  """
  @spec trouble_over_event(deploy(), :address_put_back | :put_right | :changed, DateTime.t()) :: TicketEvents.Event.t()
  def trouble_over_event(deploy, what, now) do
    environment = Store.get(Environment, deploy.environment_id)
    what = if what == :put_right and wrong?(environment), do: :changed, else: what
    event("infrastructure.deploy_trouble_over", deploy, environment, now, %{outcome: Atom.to_string(what)})
  end

  defp wrong?(%{id: id, status: status}) do
    deploys = of_environment(id)
    status != "live" or Enum.any?(deploys, &is_binary(&1.trouble)) or Enum.any?(deploys, &(&1.state == "live" and AddressKeeper.wrong?(&1)))
  end

  defp event(type, %{state: "failed"} = deploy, environment, now), do: event(type, deploy, environment, now, %{commit: deploy.commit, state: "failed", cause: deploy.cause})
  defp event(type, deploy, environment, now), do: event(type, deploy, environment, now, %{commit: deploy.commit, state: deploy.state})

  defp event(type, deploy, environment, now, more) do
    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)

    payload = %{
      deploy_id: deploy.id,
      environment_id: environment.id,
      repository_id: environment.repository_id,
      name: environment.name,
      host_id: deploy.host_id
    }

    {:ok, event} = TicketEvents.build(repo_key, issue_id, type, Map.merge(payload, more), at: now)
    event
  end

  @doc "The services of an environment's live version and of its data, each with its health as its host last said it."
  @spec health(map(), deploy() | nil, map() | nil) :: %{String.t() => String.t()}
  def health(_environment, nil, _host), do: %{}

  def health(environment, %{plan: plan} = deploy, host) do
    reported = (host && host.last_report["services"]) || %{}
    data_project = get_in(environment, [:adopted_data, "project"]) || Compose.project_name(environment.repository_id, environment.name)

    app =
      case plan do
        %{"adopted" => %{"project" => project}} -> &"#{project}/#{&1}"
        _deployed -> &"#{plan["app"]["project"]["name"]}/#{Compose.app_service(&1, deploy.id)}"
      end

    names = Enum.map(plan["services"], &{&1, app.(&1)}) ++ Enum.map(plan["data_services"], &{&1, "#{data_project}/#{&1}"})
    for {name, at} <- names, state = reported[at], into: %{}, do: {name, state}
  end

  defp now, do: DateTime.utc_now()
end
