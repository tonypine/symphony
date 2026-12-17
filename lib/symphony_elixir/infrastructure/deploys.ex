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
    until the address is back, its version stays up.

  What is refused after a deploy ended (`trouble`: the way back, an old DNS record, an app by hand to remove) is
  said on it and on its environment, and tried again, less and less often. The adoption of a site runs here too, as a deploy of the
  kind `adopted` (`SymphonyElixir.Infrastructure.Adoption`).

  Each stage can be done again: Symphony restarting goes on from the row. One deploy runs on a host at a time.
  """

  alias SymphonyElixir.Infrastructure

  alias SymphonyElixir.Infrastructure.{
    Adoption,
    CommandStream,
    Compose,
    Deploy,
    DeployPlan,
    DeployRunner,
    Entity,
    Environment,
    EnvironmentRevision,
    Host,
    HostProjects,
    Reachability,
    Store
  }

  alias SymphonyElixir.Infrastructure.Drivers.Cloudflare
  alias SymphonyElixir.RemoteRuns.Placement
  alias SymphonyElixir.TicketEvents

  # How many times in a row the address must answer the new version, and for how long it may not.
  @answers 3
  @address_seconds 10 * 60
  # What is refused after a deploy ended is tried again after 5 seconds, then each time after twice as long.
  @retry_seconds 5
  @longest_retry_seconds 5 * 60
  # How long a host may say nothing of a deploy it was given.
  @host_seconds 30 * 60
  @output_bytes 8_192
  @step_names ~w(pull data migrate start)
  @titles %{
    "tunnel" => "Make the host reachable",
    "pull" => "Download the new version",
    "data" => "Connect to the data",
    "migrate" => "Update the database",
    "start" => "Start the new version",
    "address" => "Send visitors to the new version"
  }

  @typedoc "A deploy's record."
  @type deploy :: Entity.record()

  @typedoc "Why a deploy was refused: nothing changed."
  @type refusal ::
          {:error,
           {:not_found | :deploy_running | :plan_outdated, String.t()}
           | {:cannot_deploy, [DeployPlan.problem()]}
           | term()}

  # Asking for a deploy

  @doc "What deploying `commit` (nil: the newest of the base branch) to the environment would do. It changes nothing."
  @spec plan(String.t(), String.t() | nil) :: {:ok, DeployPlan.t()} | refusal()
  def plan(environment_id, commit \\ nil) when is_binary(environment_id) do
    with {:ok, subject} <- read(environment_id), do: DeployPlan.build(subject, %{id: Entity.new_id(Deploy.prefix(), now()), commit: commit})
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
          optional(:planned) => %{optional(:revision_id) => String.t() | nil, optional(:live_id) => String.t() | nil}
        }) :: {:ok, deploy()} | refusal()
  def start(environment_id, %{commit: commit, by: _by} = asked) when is_binary(environment_id) do
    now = now()
    id = Entity.new_id(Deploy.prefix(), now)

    with {:ok, subject} <- read(environment_id),
         {:ok, plan} <- DeployPlan.build(subject, %{id: id, commit: commit}),
         :ok <- newest_read(plan),
         :ok <- passwords(subject.environment, plan),
         {:ok, deploy, _events} <- Store.write(fn -> insert(subject, id, plan, Map.put_new(asked, :planned, %{}), now) end) do
      :ok = DeployRunner.wake()
      {:ok, deploy}
    end
  end

  # A plan says it is not of the newest commit; a deploy of "the newest" that is another is refused.
  defp newest_read(%{"unread" => nil}), do: :ok
  defp newest_read(%{"unread" => %{"error" => error}}), do: {:error, {:cannot_deploy, [DeployPlan.problem("The newest commit could not be read: #{error}. Name the commit, or try again.")]}}

  defp read(environment_id) do
    Store.read(fn ->
      case {Store.get(Environment, environment_id), Enum.any?(of_environment(environment_id), &(&1.kind == "adopted" and &1.state == "running"))} do
        {nil, _adopting?} ->
          {:error, {:not_found, environment_id}}

        {_environment, true} ->
          {:error, {:deploy_running, "The site is being taken over: wait for it to end."}}

        {environment, false} ->
          {:ok,
           %{
             environment: environment,
             revision: environment.current_revision_id && Store.get(EnvironmentRevision, environment.current_revision_id),
             host: environment.host_id && Store.get(Host, environment.host_id),
             live: live(environment_id)
           }}
      end
    end)
  end

  defp live_id(live), do: live && live.id

  defp live(environment_id), do: Deploy |> Store.where(:environment_id, environment_id) |> Enum.filter(&(&1.state == "live")) |> List.last()

  # The data's passwords are made once. A database a person started keeps its own, which its adoption brought.
  defp passwords(environment, %{"data_project" => nil, "app" => %{data: data}}) when data != nil do
    names = for service <- environment.adopted_data["services"], do: "#{environment.repository_id}/#{environment.name}/#{String.upcase(service)}_PASSWORD"

    case Enum.reject(names, &Infrastructure.application_secret?/1) do
      [] -> :ok
      missing -> {:error, {:cannot_deploy, [DeployPlan.problem("Symphony no longer holds #{Enum.join(missing, " and ")}.")]}}
    end
  end

  defp passwords(_environment, %{"data_project" => nil}), do: :ok
  defp passwords(_environment, %{"data_project" => project}), do: Infrastructure.generate_passwords(Enum.map(project.secrets, & &1.name))

  defp insert(%{environment: environment, live: live}, id, plan, %{by: by, planned: planned}, now) do
    {commit, revision_id} = {plan["commit"], plan["revision_id"]}
    current = %{revision_id: Store.get(Environment, environment.id).current_revision_id, live_id: live_id(live(environment.id))}
    outdated? = current != Map.merge(%{revision_id: revision_id, live_id: live_id(live)}, planned)

    case Enum.find(Store.where(Deploy, :host_id, plan["host_id"]), &(&1.state == "running")) do
      nil when outdated? ->
        {:error, {:plan_outdated, "#{environment.name}'s settings or its live version changed since this plan was read: read the plan again."}}

      nil ->
        deploy =
          Entity.new(
            Deploy,
            %{
              id: id,
              environment_id: environment.id,
              revision_id: plan["revision_id"],
              host_id: plan["host_id"],
              from_host_id: live && live.host_id,
              kind: "deploy",
              commit: plan["commit"],
              started_by: by,
              plan: plan,
              state: "running",
              stage: "tunnel",
              stage_at: DateTime.to_iso8601(now),
              steps: [],
              cleanup: []
            },
            now
          )

        :ok = Store.insert(Deploy, deploy)
        :ok = show(environment.id, now)
        {:ok, deploy, [event("infrastructure.deploy_started", deploy, environment, now)]}

      %{environment_id: environment_id, commit: ^commit, revision_id: ^revision_id} = same when environment_id == environment.id ->
        {:ok, same, []}

      _other ->
        {:error, {:deploy_running, "Another deploy is running on this host: wait for it to end."}}
    end
  end

  # Reading

  @doc "The deploys of an environment, oldest first. Runs inside a transaction."
  @spec of_environment(String.t()) :: [deploy()]
  def of_environment(environment_id), do: Store.where(Deploy, :environment_id, environment_id)

  @doc "The deploys with something left to do, oldest first: running, with an address to put back, or with a DNS record to remove."
  @spec unfinished() :: [deploy()]
  def unfinished, do: Store.read(fn -> Enum.filter(Store.all(Deploy), &(&1.state == "running" or undo?(&1) or cleanup?(&1))) end)

  defp undo?(deploy), do: deploy.state == "failed" and deploy.stage == "undo"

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
      adopted: for(%{"project" => project, "state" => state} = report <- List.wrap(adopted), is_binary(project), state in ~w(kept removed failed), do: Map.take(report, ~w(project state error)))
    }
  end

  defp read_deploy(deploy) do
    steps =
      for %{"name" => name, "state" => state} = step <- List.wrap(deploy["steps"]), name in @step_names, state in ~w(running done failed) do
        step |> Map.take(~w(name state started_at)) |> Map.put("seconds", if(is_integer(step["seconds"]), do: step["seconds"]))
      end

    texts = for key <- ~w(error output migration_output), text = deploy[key], is_binary(text), text != "", into: %{}, do: {key, shorten(text)}
    deploy |> Map.take(~w(id state)) |> Map.put("steps", steps) |> Map.merge(texts)
  end

  defp shorten(text) when byte_size(text) <= @output_bytes, do: text
  defp shorten(text), do: text |> binary_part(byte_size(text) - @output_bytes, @output_bytes) |> String.replace_invalid("")

  @doc """
  Brings the deploys of the host `host_id` to what its agent just said (`read_report/2`), and wakes the runner.
  An app Symphony took over is done with once the agent removed it. What the agent could not do of a project taken
  over is the trouble of the deploy that stands for it.
  """
  @spec after_report(String.t(), %{deploys: [map()], adopted: [map()]}) :: :ok
  def after_report(_host_id, %{deploys: [], adopted: []}), do: :ok

  def after_report(host_id, %{deploys: deploys, adopted: adopted}) do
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
        trouble(deploy, if(failed != [], do: Enum.join(failed, " ")), now)
    end
  end

  # What is not done yet, why, and that nobody has to do anything: everything that ends here is tried again.
  defp unfinished_message(what, cause), do: "#{what}: #{String.trim_trailing(cause, ".")}. Symphony tries again by itself."

  # Keeps what is still to be done of `deploy` and was refused, nil for nothing, and shows it. Said once, not at
  # each try. Runs inside a transaction.
  defp trouble(deploy, trouble, now) do
    case Store.get(Deploy, deploy.id) do
      %{trouble: ^trouble} ->
        []

      %{environment_id: environment_id} ->
        {:ok, deploy} = Store.update(Deploy, deploy.id, %{trouble: trouble}, now)
        :ok = show(environment_id, now)
        if trouble, do: [event("infrastructure.deploy_trouble", deploy, Store.get(Environment, environment_id), now)], else: []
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
  Does the next thing of the deploy `deploy_id`: `:again` when there is more to do at once, `:wait` when it
  waits (for its host, for the address, for Cloudflare to answer), `:ended` when nothing is left.
  """
  @spec advance(String.t(), DateTime.t()) :: :again | :wait | :ended
  def advance(deploy_id, %DateTime{} = now) when is_binary(deploy_id) do
    {deploy, environment, host} =
      Store.read(fn ->
        deploy = Store.get(Deploy, deploy_id)
        {deploy, Store.get(Environment, deploy.environment_id), Store.get(Host, deploy.host_id)}
      end)

    at = %{deploy: deploy, environment: environment, host: host, now: now}

    cond do
      deploy.state == "running" and deploy.kind == "adopted" -> Adoption.carry_out(at)
      deploy.state == "running" -> stage(deploy.stage, at)
      resting?(deploy, now) -> :wait
      undo?(deploy) -> undo(at)
      cleanup?(deploy) -> clean_up(at)
      true -> :ended
    end
  end

  defp resting?(%{retry: %{"at" => at}}, now), do: DateTime.before?(now, time(at))
  defp resting?(_deploy, _now), do: false

  defp stage("tunnel", %{deploy: %{plan: %{"address" => nil}}} = at), do: to_host(at, [], %{})

  defp stage("tunnel", %{deploy: %{plan: %{"address" => address}}, host: host} = at) do
    with {:ok, input} <- access(address),
         {:ok, tunnel_id} <- tunnel(input, address, at),
         {:ok, token} <- Cloudflare.tunnel_token(input, address["account_id"], tunnel_id),
         {:ok, _secret_id} <- Infrastructure.put_secret("application_secret", HostProjects.tunnel_secret(host.id), token) do
      tunnel = %{"id" => tunnel_id, "account_id" => address["account_id"], "domain_provider_account_id" => address["domain_provider_account_id"]}
      to_host(at, [step("tunnel", "done", at)], %{tunnel: tunnel})
    else
      {:refused, sentence} -> failed(at, [step("tunnel", "failed", at)], sentence)
      {:error, reason} -> failed(at, [step("tunnel", "failed", at)], Infrastructure.refusal_message(reason))
    end
  end

  defp stage("host", %{deploy: deploy, host: host, now: now} = at) do
    # The report itself, which the deploy may not have been brought to yet.
    said = Enum.find((host.last_report || %{})["deploys"] || [], &(&1["id"] == deploy.id))
    told = if said, do: told(deploy, said)

    case {said["state"], deploy.plan["address"]} do
      {"failed", _address} -> failed(at, %{told | cause: told.cause || "#{host.name} gave no reason."})
      {"started", nil} -> live(at, told)
      {"started", address} -> to_address(at, Map.merge(told, %{stage: "address", steps: told.steps ++ [running("address", now)], address: address}))
      {_not_ended, _address} -> awaited(at, seconds_since(last_heard(deploy, host, said), now))
    end
  end

  defp stage("address", %{deploy: %{address: %{"switched" => true}} = deploy, now: now} = at) do
    address = deploy.address
    answers = address["answers"]

    case answered(address["hostname"], at) do
      :ok when answers + 1 >= @answers ->
        live(at, %{steps: finish("address", "done", deploy.steps, now)})

      :ok ->
        _moved = move(at, %{address: Map.put(address, "answers", answers + 1)})
        :wait

      {:error, cause} ->
        unanswered(at, "#{address["hostname"]} does not answer the new version: #{cause}.", seconds_since(deploy.stage_at, now))
    end
  end

  # What the address is now is kept before it is changed, so that a failure can put it back whenever it comes.
  defp stage("address", %{deploy: %{address: address} = deploy} = at) do
    case connector(at) do
      {:error, cause} -> unconnected(at, cause, seconds_since(deploy.stage_at, at.now))
      :ok when is_map_key(address, "before") -> switch(at)
      :ok -> look(at)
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
  defp unconnected(%{deploy: deploy, now: now} = at, cause, seconds) when seconds > @address_seconds do
    changes = undone_next(deploy, "#{deploy.address["hostname"]} was not switched to the new version: #{cause}.", now)
    failed(at, if(is_map_key(deploy.address, "before"), do: changes, else: Map.delete(changes, :stage)))
  end

  defp unconnected(_at, _cause, _seconds), do: :wait

  defp look(%{deploy: %{address: address} = deploy, environment: environment, host: host} = at) do
    with {:ok, input} <- access(address),
         {:ok, record} <- own_record(input, address, DeployPlan.record_comment(environment)) do
      {before, targets} =
        case not_back(deploy) do
          %{address: %{"before" => before, "targets" => targets}} -> {before, targets}
          nil -> {record && Map.take(record, ~w(content proxied comment ttl)), []}
        end

      target = target(host)
      move(at, %{address: Map.merge(address, %{"before" => before, "target" => target, "targets" => Enum.uniq([target | targets])})})
    else
      refused -> failed(at, %{cause: sentence(refused), steps: finish("address", "failed", deploy.steps, at.now)})
    end
  end

  # The ingress first: the DNS record then points at a tunnel that knows the address.
  defp switch(%{deploy: deploy, environment: environment, host: host, now: now} = at) do
    %{"zone_id" => zone_id, "hostname" => hostname, "target" => target} = address = deploy.address
    comment = DeployPlan.record_comment(environment)

    with {:ok, input} <- access(address),
         :ok <- put_ingress(input, host, deploy),
         {:ok, record} <- Cloudflare.claim_cname(input, zone_id, hostname, target, comment) do
      address = Map.merge(address, %{"switched" => true, "answers" => 0, "record_id" => record.id})
      _moved = move(at, %{stage_at: DateTime.to_iso8601(now), address: address})
      :ok = tell(host.id)
      :wait
    else
      refused -> failed(at, undone_next(deploy, sentence(refused), now))
    end
  end

  defp undone_next(deploy, cause, now), do: %{stage: "undo", cause: cause, steps: finish("address", "failed", deploy.steps, now)}

  # What Cloudflare does not take now is tried again: the version that failed is up until the address is back. The
  # record first: its tunnel of before still knows the address.
  defp undo(%{deploy: deploy, environment: environment, host: host} = at) do
    with {:ok, input} <- access(deploy.address),
         :ok <- put_back(input, deploy, DeployPlan.record_comment(environment)),
         :ok <- put_ingress(input, host, nil) do
      settled(at, %{stage: nil})
      :ok = tell(deploy.host_id)
      :ended
    else
      refused -> troubled(at, "The address is not back on the old version yet", refused)
    end
  end

  # Read again by its name: a switch whose answer was lost left no id, and a record that points neither where this
  # deploy nor one it took over from sent it is not theirs.
  defp put_back(input, %{address: %{"before" => before, "zone_id" => zone_id} = address} = deploy, comment) do
    with {:ok, record} <- own_record(input, address, comment) do
      cond do
        taken?(deploy) or record == nil or record["content"] not in address["targets"] or record["content"] == before["content"] -> :ok
        before == nil -> Cloudflare.delete_cname(input, zone_id, record["id"], record["content"])
        true -> Cloudflare.restore_cname(input, zone_id, record["id"], address["hostname"], before)
      end
    end
  end

  # The address's record when it is Symphony's, nil when it has none or it is someone else's.
  defp own_record(input, address, comment) do
    with {:ok, records} <- Cloudflare.records(input, address["zone_id"], address["hostname"]),
         do: {:ok, Enum.find(records, &match?(%{"type" => "CNAME", "comment" => ^comment}, &1))}
  end

  # Whether a later deploy has the address by now: what it was before is then that one's to put back.
  defp taken?(deploy) do
    Enum.any?(same_address(deploy), &(later?(&1, deploy) and (&1.state == "live" or (&1.state == "running" and is_map_key(&1.address, "before")))))
  end

  # The earlier deploy that failed and has not put the address back: what it found is what there was, unless a later
  # one has the address by now.
  defp not_back(deploy) do
    Enum.find(same_address(deploy), &(undo?(&1) and not taken?(&1) and later?(deploy, &1) and is_map_key(&1.address, "before")))
  end

  defp same_address(%{address: %{"hostname" => hostname}}), do: Store.read(fn -> Enum.filter(Store.all(Deploy), &(&1.address["hostname"] == hostname)) end)
  defp later?(one, other), do: {one.created_at, one.id} > {other.created_at, other.id}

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

  defp sentence({:refused, sentence}), do: sentence
  defp sentence({:error, reason}), do: Infrastructure.refusal_message(reason)

  defp unanswered(%{deploy: deploy, now: now} = at, cause, seconds) when seconds > @address_seconds, do: failed(at, undone_next(deploy, cause, now))

  # The answers count in a row.
  defp unanswered(%{deploy: %{address: address}} = at, _cause, _seconds) do
    if address["answers"] > 0, do: move(at, %{address: Map.put(address, "answers", 0)})
    :wait
  end

  # The tunnel has the host's id in its name, as hosts may share a name. That Symphony is about to make it is
  # kept first: one found by that name with nothing kept is someone else's, and one whose making was cut short
  # before Cloudflare's answer is the host's.
  defp tunnel(input, %{"account_id" => account_id}, %{host: host, now: now}) do
    name = "symphony-host-#{host.id}"
    making = %{"making" => name, "account_id" => account_id}

    with nil <- HostProjects.tunnel(host),
         :ok <- if(host.tunnel == making, do: :ok, else: unused(input, account_id, name)),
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

  defp target(host), do: host.tunnel["id"] <> ".cfargotunnel.com"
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

  # The address

  # What the host's tunnel sends where: the live versions on the host, with the one the address is being switched
  # to, `switching` or another deploy that did already, in the place of the one it replaces.
  defp put_ingress(input, host, switching) do
    own = Store.read(fn -> Store.where(Deploy, :host_id, host.id) end)
    live = Enum.filter(own, &(&1.state == "live"))
    switched = Enum.filter(own, &(&1.state == "running" and &1.address["switched"] == true))

    rules =
      (live ++ switched ++ List.wrap(switching))
      |> Enum.filter(& &1.address)
      |> Map.new(&{&1.address["hostname"], &1})
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn {hostname, deploy} ->
        [
          %{"hostname" => hostname, "path" => "^#{Regex.escape(marker_path(deploy.id))}$", "service" => "http_status:204"},
          %{"hostname" => hostname, "service" => deploy.plan["public"]["upstream"]}
        ]
      end)

    Cloudflare.put_ingress(input, host.tunnel["account_id"], host.tunnel["id"], rules ++ [%{"service" => "http_status:404"}])
  end

  # The old address goes only now that the new one answers. What Cloudflare does not take is tried again.
  defp clean_up(%{deploy: deploy, host: host} = at) do
    with {:ok, input} <- access(hd(deploy.cleanup)),
         :ok <- Enum.reduce_while(deploy.cleanup, :ok, &removed(input, &1, &2)),
         :ok <- put_ingress(input, host, nil) do
      settled(at, %{cleanup: []})
      :ended
    else
      refused -> troubled(at, "The old address is not removed yet", refused)
    end
  end

  defp removed(input, record, :ok) do
    case Cloudflare.delete_cname(input, record["zone_id"], record["record_id"], record["target"]) do
      :ok -> {:cont, :ok}
      refused -> {:halt, refused}
    end
  end

  # The ends

  defp live(%{deploy: deploy, environment: environment, now: now}, changes) do
    {:ok, deploy, _events} =
      Store.write(fn ->
        before = Enum.filter(of_environment(environment.id), &(&1.state == "live"))
        for old <- before, do: {:ok, _old} = Store.update(Deploy, old.id, %{state: "replaced"}, now)
        hostname = deploy.address["hostname"]
        left = for %{address: %{"record_id" => id} = address} when is_binary(id) <- before, address["hostname"] != hostname, do: address

        changes = Map.merge(changes, %{state: "live", stage: nil, cause: nil, output: nil, cleanup: left})
        {:ok, deploy} = Store.update(Deploy, deploy.id, Map.put(changes, :finished_at, DateTime.to_iso8601(now)), now)
        {:ok, environment} = Store.update(Environment, environment.id, %{applied_revision_id: deploy.revision_id}, now)
        :ok = show(environment.id, now)
        {:ok, deploy, [event("infrastructure.deploy_finished", deploy, environment, now)]}
      end)

    :ok = tell(deploy.host_id)
    if cleanup?(deploy), do: :again, else: :ended
  end

  defp failed(at, steps, cause), do: failed(at, %{steps: steps, cause: cause})
  defp failed(at, cause) when is_binary(cause), do: failed(at, %{cause: cause})

  # With the stage `undo` in `changes` the address is put back next, and only then is the version taken down.
  defp failed(%{deploy: deploy, environment: environment, now: now}, changes) do
    {:ok, deploy, _events} =
      Store.write(fn ->
        {:ok, deploy} = Store.update(Deploy, deploy.id, Map.merge(%{state: "failed", stage: nil, finished_at: DateTime.to_iso8601(now)}, changes), now)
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
        {:ok, moved} = Store.update(Deploy, deploy.id, changes, now)
        :ok = show(environment.id, now)
        {:ok, moved, if(changes[:stage], do: [event("infrastructure.deploy_step", moved, environment, now)], else: [])}
      end)

    :again
  end

  # The host's agent makes a pass at once; one that is away makes it when it is back.
  defp tell(host_id) do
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
  `current`, `failed` or `pending`) and its `seconds` once it ended.
  """
  @spec steps(deploy()) :: [%{String.t() => term()}]
  def steps(%{plan: plan, steps: steps}) do
    address? = plan["address"] != nil
    {data?, migration?} = {get_in(plan, ["app", "data"]) != nil, plan["migration"] != nil}
    expected = [{"tunnel", address?}, {"pull", true}, {"data", data?}, {"migrate", migration?}, {"start", true}, {"address", address?}]
    ended? = Enum.any?(steps, &(&1["state"] == "failed"))

    {rows, _current?} =
      Enum.map_reduce(for({name, true} <- expected, do: name), ended?, fn name, current? ->
        case Enum.find(steps, &(&1["name"] == name)) do
          %{"state" => "done", "seconds" => seconds} -> {row(name, "done", seconds), current?}
          %{"state" => "failed", "seconds" => seconds} -> {row(name, "failed", seconds), true}
          _not_ended when current? -> {row(name, "pending", nil), true}
          _not_ended -> {row(name, "current", nil), true}
        end
      end)

    rows
  end

  defp row(name, state, seconds), do: %{"title" => @titles[name], "state" => state, "seconds" => seconds}

  @doc "Brings the environment's own row, which its page reads, to where its last deploy stands and what is refused of any. Runs inside a transaction."
  @spec show(String.t(), DateTime.t()) :: :ok
  def show(environment_id, now) do
    deploys = of_environment(environment_id)
    trouble = for %{trouble: trouble} when is_binary(trouble) <- deploys, do: trouble

    changes =
      case List.last(deploys) do
        %{state: "running", kind: "adopted"} -> %{status: "applying", steps: nil, cause: nil}
        %{state: "running"} = deploy -> %{status: "applying", steps: steps(deploy), cause: nil}
        %{state: "failed", kind: kind} = deploy -> %{status: "failed", steps: if(kind == "deploy", do: steps(deploy)), cause: Enum.join([deploy.cause | trouble], " ")}
        _live -> %{status: "live", steps: nil, cause: if(trouble != [], do: Enum.join(trouble, " "))}
      end

    {:ok, _environment} = Store.update(Environment, environment_id, changes, now)
    :ok
  end

  defp event("infrastructure.deploy_trouble" = type, deploy, environment, now),
    do: event(type, deploy, environment, now, %{deploy_state: deploy.state, cause: deploy.trouble})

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
