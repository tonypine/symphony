defmodule SymphonyElixir.Infrastructure.Adoption do
  @moduledoc """
  Takes over a site a person put up on a host by hand, with no moment of downtime and its data where it is.

  The site is two Compose projects on the environment's host: its data's, named as Symphony would name the
  environment's own (`<repository>-<environment>`), and its app's, which a person names. Its address reaches it
  through a Cloudflare tunnel whose connector is in the app's project.

  `read/2` says what would be taken over and what would change, and changes nothing: not the host, not Cloudflare,
  not Symphony's store. Its `digest` is of all it found. `adopt/3` needs that digest, reads again and refuses when
  anything is different. It then only claims the environment and its host, in one write that looks once more at what
  Symphony itself holds, as a deploy of the kind `adopted` that runs: of several at once, one does it. The deploys'
  runner carries it out (`carry_out/1`), each step safe to do again, so one cut short goes on from its row; a
  refusal ends it as failed, with nothing that serves changed, and it can be asked for again. Once it is done:

  - the data's containers, volumes and files stay as they are, kept up by the host's agent;
  - its passwords are copied from the host's files to Symphony's secret store, and its tunnel's token. A host that
    has a tunnel of its own already keeps that one, and the first deploy moves the address to it;
  - Symphony's connector runs beside the person's, both able to reach the app;
  - the DNS record is marked as Symphony's, its content unchanged;
  - the app is that deploy, live, which the first real deploy replaces. Only then are its
    containers and networks removed, never a volume or a file.
  """

  alias SymphonyElixir.Infrastructure

  alias SymphonyElixir.Infrastructure.{
    CommandStream,
    Compose,
    Deploy,
    DeployPlan,
    DeployRunner,
    Deploys,
    Entity,
    Environment,
    EnvironmentRevision,
    Host,
    HostMemory,
    HostProjects,
    HostReading,
    HostTunnel,
    Store
  }

  alias SymphonyElixir.Infrastructure.Drivers.Cloudflare
  alias SymphonyElixir.TicketEvents

  @connector_image "cloudflare/cloudflared"
  # How long an adoption waits for its host to be connected.
  @away_seconds 10 * 60
  # The data services a person's site can be taken over with, and what each one's password file must open: `Compose`
  # writes the addresses for this user and database.
  @opens %{"postgres" => "the user app and the database app", "redis" => "the default user"}

  @typedoc """
  What was read: `adopts`, `changes` and `stays` are a person's lines, `blocked` why it can't be done (empty when
  it can), and `digest` what `adopt/3` takes.
  """
  @type reading :: %{
          adopts: [String.t()],
          changes: [String.t()],
          stays: [String.t()],
          blocked: [String.t()],
          digest: String.t()
        }

  @doc "What adopting the app project `app_project` into the environment would do. It changes nothing."
  @spec read(String.t(), String.t()) :: {:ok, reading()} | {:error, term()}
  def read(environment_id, app_project) when is_binary(environment_id) and is_binary(app_project) do
    with {:ok, subject} <- subject(environment_id),
         {:ok, found} <- look(subject, app_project) do
      {:ok, reading(subject, found)}
    else
      {:error, {:going, _deploy}} -> refuse("The environment is being taken over already.")
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Has what `read/2` read adopted, when `confirmed` is its digest and nothing changed since, and answers the deploy
  that does it; the same asked again answers it too. `by` is who asked.
  """
  @spec adopt(String.t(), String.t(), %{confirmed: String.t(), by: String.t() | nil}) :: {:ok, Deploys.deploy()} | {:error, term()}
  def adopt(environment_id, app_project, %{confirmed: confirmed, by: by}) do
    with {:ok, subject} <- subject(environment_id),
         {:ok, found} <- look(subject, app_project),
         %{blocked: [], digest: ^confirmed} <- reading(subject, found),
         {:ok, deploy, _events} <- Store.write(fn -> claim(subject, found, confirmed, by) end) do
      :ok = DeployRunner.wake()
      {:ok, deploy}
    else
      %{blocked: [_ | _] = sentences} -> {:error, {:cannot_adopt, sentences}}
      %{blocked: []} -> changed_since()
      {:error, {:going, %{plan: %{"adopts" => %{"digest" => ^confirmed}}} = deploy}} -> {:ok, deploy}
      {:error, {:going, _another}} -> refuse("The environment is being taken over already.")
      {:error, reason} -> {:error, reason}
    end
  end

  defp changed_since, do: refuse("What is there changed since it was read: read it again.")

  defp subject(environment_id), do: Store.read(fn -> stored_subject(environment_id) end)

  defp stored_subject(environment_id) do
    with %{} = environment <- Store.get(Environment, environment_id) || {:error, {:not_found, environment_id}},
         # Read again inside the claim's transaction: a removal that started meanwhile is not taken over.
         nil <- Map.get(environment, :removal) && {:error, {:environment_removing, "#{environment.name} is being removed."}},
         %{} = revision <- (environment.current_revision_id && Store.get(EnvironmentRevision, environment.current_revision_id)) || refuse("Save the environment first."),
         %{} = host <- Store.get(Host, environment.host_id) || refuse("The environment's host is gone: choose another."),
         [] <- Enum.reject(Deploys.of_environment(environment_id), &(&1.state == "failed")),
         nil <- Enum.find(Store.where(Deploy, :host_id, host.id), &(&1.state == "running")) do
      data_project = Compose.project_name(environment.repository_id, environment.name)
      names = Enum.map(Map.keys(@opens), &password_name(environment, &1))
      held = Enum.filter(names, &Infrastructure.application_secret?/1)
      {:ok, %{environment: environment, revision: revision, host: host, data_project: data_project, held: held}}
    else
      {:error, reason} -> {:error, reason}
      [%{kind: "adopted", state: "running"} = going | _others] -> {:error, {:going, going}}
      [_deployed | _others] -> refuse("The environment is deployed already.")
      %{state: "running"} = running -> refuse(Deploys.busy_message(running))
    end
  end

  defp refuse(sentence), do: {:error, {:cannot_adopt, [sentence]}}

  # Looking: the host first, then Cloudflare, each only read.

  defp look(%{data_project: project}, project),
    do: refuse("#{project} holds the site's data: taking over its app there would remove the database. The app must be in a project of its own.")

  defp look(subject, app_project) do
    with :ok <- carries_deploys(subject.host),
         {:ok, facts} <- host_facts(subject, app_project),
         {:ok, address} <- address(subject) do
      {:ok, %{facts: facts, address: address, app_project: app_project}}
    end
  end

  defp carries_deploys(%{last_report: %{"carries_deploys" => true}}), do: :ok
  defp carries_deploys(host), do: refuse("The agent on #{host.name} is too old to take a project over: it updates itself within minutes.")

  defp host_facts(%{host: host, data_project: data_project}, app_project) do
    case HostReading.projects(host.id, [data_project, app_project]) do
      {:ok, [%{"name" => ^data_project} = data, %{"name" => ^app_project} = app]} ->
        {:ok, %{data: read_project(data), app: read_project(app)}}

      {:ok, _other} ->
        refuse("The host's answer could not be read.")

      {:error, sentence} ->
        refuse(sentence)
    end
  end

  # What a host has none of is absent or null in its answer.
  defp read_project(project) do
    containers = for container <- project["containers"] || [], do: Map.merge(container, %{"image" => container["image"] || "", "secrets" => container["secrets"] || []})
    Map.merge(project, %{"containers" => containers, "volumes" => project["volumes"] || []})
  end

  defp address(%{revision: %{addresses: addresses}}) when map_size(addresses) != 1, do: refuse("The environment must have one address, the site's.")

  defp address(%{revision: %{addresses: addresses}}) do
    [%{"name" => hostname} = domain] = Map.values(addresses)

    with {:ok, input} <- Infrastructure.domain_account_access(domain["domain_provider_account_id"]),
         {:ok, zone} <- Cloudflare.zone_of(input, hostname),
         {:ok, records} <- Cloudflare.records(input, zone.zone_id, hostname),
         {:ok, record, tunnel_id} <- tunnel_record(records, hostname),
         {:ok, configuration} <- Cloudflare.configuration(input, zone.account_id, tunnel_id) do
      {:ok,
       %{
         hostname: hostname,
         zone_id: zone.zone_id,
         account_id: zone.account_id,
         domain_provider_account_id: domain["domain_provider_account_id"],
         record: Map.take(record, ["id", "name", "type", "content", "proxied", "ttl", "comment"]),
         tunnel_id: tunnel_id,
         ingress: configuration["ingress"] || [],
         settings: configuration |> Map.delete("ingress") |> Map.reject(fn {_name, value} -> value in [nil, %{}, %{"enabled" => false}] end)
       }}
    else
      {kind, sentence} when kind in [:refused, :unanswered] -> refuse(sentence)
      {:error, {:cannot_adopt, _sentences}} = refused -> refused
      {:error, reason} -> refuse(Infrastructure.refusal_message(reason))
    end
  end

  defp tunnel_record([%{"type" => "CNAME", "content" => content} = record], hostname) do
    case String.split(content, ".cfargotunnel.com") do
      [tunnel_id, ""] -> {:ok, record, tunnel_id}
      _elsewhere -> refuse("#{hostname} points at #{content}, not at a Cloudflare tunnel.")
    end
  end

  defp tunnel_record(_records, hostname), do: refuse("#{hostname} has no CNAME to a Cloudflare tunnel.")

  # What it means

  defp reading(subject, %{facts: facts, address: address, app_project: app_project} = found) do
    blocked = blocked(subject, found)
    volumes = facts.data["volumes"]

    %{
      adopts:
        for(container <- facts.data["containers"], do: "#{container["service"]} in #{facts.data["name"]} (#{container["image"]}, #{state(container)})") ++
          Enum.map(volumes, &"volume #{&1}") ++
          for(container <- running(facts.app), do: "#{container["service"]} in #{app_project} (#{short(container["image"])}, #{state(container)})") ++
          if(moved_to(subject.host, address), do: [], else: ["tunnel #{address.tunnel_id}"]) ++
          ["DNS record #{address.hostname}, to the tunnel #{address.tunnel_id}"],
      changes: changes(subject, found),
      stays: ["No container of #{facts.data["name"]} is restarted or made again.", "Every volume, and every file in #{folders(facts)}."],
      blocked: blocked,
      digest: digest(subject, found)
    }
  end

  defp changes(%{environment: environment, host: host} = subject, %{facts: facts, address: address, app_project: app_project}) do
    names = for service <- data_services(subject), do: password_name(environment, service)
    moved = moved_to(host, address)
    edge = Compose.edge_network()

    [
      "#{Enum.join(names, " and ")} are copied from the host's files to Symphony's secrets.",
      for(name <- names, name in subject.held, do: "The #{name} Symphony already holds is replaced by the host's."),
      if(moved, do: [], else: "The token of the tunnel #{address.tunnel_id} is copied from Cloudflare to Symphony's secrets."),
      "#{Enum.join(joining(facts.app, upstream(address)), " and ")} of #{app_project} join the network #{edge}, and Symphony's own connector starts beside them.",
      "The comment of the DNS record #{address.hostname} becomes \"#{DeployPlan.record_comment(environment)}\". It points where it did.",
      "#{promised_mb(subject, facts)} MB of #{host.name}'s memory are kept for it, so fewer tickets run there at once.",
      if(moved, do: "At the first deploy, #{address.hostname} moves to #{moved}, the tunnel #{host.name} has. #{address.tunnel_id} stays at Cloudflare with nothing connected to it.", else: []),
      "At the first deploy, the tunnel #{moved || address.tunnel_id} sends #{address.hostname} to the new version. " <>
        "Its rules for other names, and its last one for every name without a rule, stay as they are then.",
      "Once the first deploy is live, the containers and networks of #{app_project} are removed."
    ]
    |> List.flatten()
  end

  # The tunnel the host has already, when it is another than the site's.
  defp moved_to(host, %{tunnel_id: tunnel_id}) do
    case HostProjects.tunnel(host) do
      %{"id" => id} when id != tunnel_id -> id
      _none_or_this -> nil
    end
  end

  # As `HostMemory` promises it once it is taken over.
  defp promised_mb(subject, facts) do
    data_mb = memory_mb(subject, facts.data)
    taken_over = %{adopted_data: %{"services" => data_services(subject), "memory_mb" => data_mb}}
    max(data_mb + memory_mb(subject, facts.app), HostMemory.saved_mb(taken_over, subject.revision.services))
  end

  # What the project's containers may use: their limits, and for a data service without one what Symphony gives it.
  defp memory_mb(%{environment: environment}, project) do
    Enum.sum_by(running(project), fn container ->
      case container["memory_mb"] do
        limit when is_integer(limit) and limit > 0 -> limit
        _none -> (Compose.project(environment.repository_id, environment.name, %{container["service"] => %{}}) || %{memory_mb: 0}).memory_mb
      end
    end)
  end

  # A container's state is part of it, its start is not: a restart in between changes nothing taken over.
  defp digest(subject, %{facts: facts, address: address, app_project: app_project}) do
    projects = for project <- [facts.data, facts.app], do: Map.update!(project, "containers", &Enum.map(&1, fn container -> Map.drop(container, ["started_at", "health"]) end))
    seen = {subject.environment.id, subject.revision.id, subject.host.id, HostProjects.tunnel(subject.host), subject.held, app_project, projects, address}
    :sha256 |> :crypto.hash(:erlang.term_to_binary(seen, [:deterministic])) |> Base.encode16(case: :lower)
  end

  defp blocked(%{host: host} = subject, %{facts: facts, address: address, app_project: app_project}) do
    upstream = upstream(address)
    wanted = data_services(subject)
    data = facts.data["containers"]
    app = facts.app["containers"]
    other_data = services(Enum.filter(app, &data_container?/1))

    sentences([
      {data == [], "There is no project #{facts.data["name"]} on #{host.name}."},
      {running(facts.app) == [], "Nothing of the project #{app_project} runs on #{host.name}."},
      {other_data != [], "#{app_project} holds data too (#{Enum.join(other_data, ", ")}), which would be removed with it."},
      {wanted == [], "The environment has no data service on."},
      {one_folder(data) == nil and data != [], "The containers of #{facts.data["name"]} were not started from one folder."},
      {one_folder(app) == nil and app != [], "The containers of #{app_project} were not started from one folder."},
      {upstream != nil and upstream.service not in services(running(facts.app)), "The tunnel sends #{address.hostname} to #{upstream && upstream.service}, which #{app_project} does not run."},
      {connectors(facts.app) == [], "#{app_project} runs no connector of the tunnel."}
    ]) ++ tunnel_blocks(host, address, upstream) ++ Enum.flat_map(wanted, &data_blocks(subject, &1, data))
  end

  # The first deploy writes the address's rules, so that one that is more than a service for it would be lost, and the
  # connector by hand goes with it, which reaches what the tunnel's other names are sent to.
  defp tunnel_blocks(host, address, upstream) do
    tunnel = HostProjects.tunnel(host)

    sentences([
      {upstream == nil, "The tunnel has no rule that sends #{address.hostname} to a service over HTTP."},
      {other_hostnames(address) != [], "The tunnel also serves #{Enum.join(other_hostnames(address), ", ")}, which Symphony would cut off."},
      {upstream != nil and other_hostnames(address) == [] and not plain?(address),
       "The tunnel has rules or settings Symphony would not keep: it must have one rule for #{address.hostname}, with a service only, and the one for everything else."},
      {tunnel != nil and tunnel["account_id"] != address.account_id, "#{host.name} has a tunnel in another Cloudflare account."}
    ])
  end

  defp plain?(%{ingress: rules, settings: settings}) do
    bare = for rule <- rules, do: rule |> Map.reject(fn {_name, value} -> value in [nil, "", %{}] end) |> Map.keys() |> Enum.sort()
    settings == %{} and bare == [["hostname", "service"], ["service"]] and match?("http_status:" <> _status, List.last(rules)["service"])
  end

  # What a deploy will need of the data, so that it is found here and not by the first one.
  defp data_blocks(%{data_project: project}, service, containers) do
    case Enum.find(containers, &(&1["service"] == service and &1["state"] == "running" and secret_file(service) in &1["secrets"])) do
      nil ->
        ["#{service} does not run in #{project} with its password in the file /run/secrets/#{secret_file(service)}."]

      container ->
        sentences([
          {container["health"] != "healthy", "#{service} in #{project} is not healthy by a health check of its own, which every deploy waits for."},
          {"#{project}_default" not in (container["networks"] || []), "#{service} is not on the network #{project}_default, where a deploy reaches it."},
          {container["check"] != "ok", "#{service} does not open with its password for #{@opens[service]}, as a deploy connects: #{container["check"] || "the host did not say"}."}
        ])
    end
  end

  defp sentences(blocks), do: for({true, sentence} <- blocks, do: sentence)

  # By its name or by what it runs: a database in the app's project would go with it.
  defp data_container?(%{"service" => service, "image" => image}) do
    name = image |> String.split("@") |> hd() |> String.split("/") |> List.last() |> String.split(":") |> hd()
    service in Compose.rendered_services() or name in Compose.rendered_services()
  end

  defp connectors(project), do: services(Enum.filter(running(project), &String.starts_with?(&1["image"], @connector_image)))

  # `http://site:3000`, the rule of the address: the service of the app's project it reaches, and where.
  defp upstream(address) do
    with %{"service" => "http://" <> _rest = service} <- Enum.find(address.ingress, &(&1["hostname"] == address.hostname)),
         %URI{host: host, port: port} when is_binary(host) and is_integer(port) <- URI.parse(service) do
      %{service: host, url: service}
    else
      _none -> nil
    end
  end

  defp other_hostnames(address), do: for(%{"hostname" => hostname} <- address.ingress, hostname != address.hostname, uniq: true, do: hostname)
  defp running(project), do: Enum.filter(project["containers"], &(&1["state"] == "running"))
  defp services(containers), do: containers |> Enum.map(& &1["service"]) |> Enum.uniq() |> Enum.sort()
  defp joining(app, upstream), do: services(Enum.filter(running(app), &(String.starts_with?(&1["image"], @connector_image) or (upstream && &1["service"] == upstream.service))))

  defp one_folder(containers) do
    case containers |> Enum.map(& &1["folder"]) |> Enum.uniq() do
      [folder] when is_binary(folder) and folder != "" -> folder
      _none_or_several -> nil
    end
  end

  defp folders(facts), do: [facts.data, facts.app] |> Enum.map(&one_folder(&1["containers"])) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.join(" and ")
  defp state(%{"health" => health}) when health not in [nil, ""], do: health
  defp state(container), do: container["state"]

  defp short(image) do
    case String.split(image, "@sha256:") do
      [name, digest] -> "#{name}@#{String.slice(digest, 0, 12)}"
      [name] -> name
    end
  end

  defp data_services(%{revision: revision}) do
    on = Enum.map(Map.keys(revision.services || %{}), &to_string/1)
    Enum.filter(Enum.sort(Map.keys(@opens)), &(&1 in on))
  end

  defp secret_file(service), do: "#{service}_password"
  defp password_name(environment, service), do: "#{environment.repository_id}/#{environment.name}/#{String.upcase(service)}_PASSWORD"

  # Taking over: the claim first, then what it says, each step of which can be done again.

  # What Symphony holds is as it was looked at, or nothing is claimed.
  defp claim(%{environment: environment, revision: revision, host: host} = subject, found, digest, by) do
    now = DateTime.utc_now()

    with {:ok, %{environment: %{current_revision_id: current}} = again} <- subject(environment.id),
         true <- current == revision.id and again.host.id == host.id and HostProjects.tunnel(again.host) == HostProjects.tunnel(host) do
      deploy = adopted_deploy(subject, found, digest, %{by: by, now: now})
      :ok = Store.insert(Deploy, deploy)
      :ok = Deploys.show(environment.id, now)
      {:ok, deploy, []}
    else
      false -> changed_since()
      going_or_refused -> going_or_refused
    end
  end

  @doc """
  Carries out the adoption `adopt/3` claimed (`at` as `SymphonyElixir.Infrastructure.Deploys.advance/2` has it): the
  passwords and the tunnel's token to Symphony's secrets, the DNS record's comment, then the app as the live deploy.
  It waits (`:wait`) for a host that is away, as after Symphony's own restart, and for an answer of Cloudflare's,
  for #{div(@away_seconds, 60)} minutes.
  """
  @spec carry_out(%{deploy: Deploys.deploy(), environment: map(), host: map(), now: DateTime.t(), began: integer()}) :: :ended | :wait
  def carry_out(%{deploy: %{plan: %{"adopts" => adopts, "address" => address}}, environment: environment, host: host} = at) do
    with {:ok, passwords} <- passwords(host, adopts["data"]["project"], adopts["data"]["services"]),
         {:ok, input} <- Infrastructure.domain_account_access(address["domain_provider_account_id"]),
         {:ok, token} <- tunnel_token(input, adopts["tunnel"], host),
         :ok <- put_secrets(token ++ Enum.map(passwords, fn {service, password} -> {password_name(environment, service), password} end)),
         :ok <- mark(input, adopts["record"], at) do
      taken_over(at)
    else
      {kind, sentence} when kind in [:away, :unanswered] -> wait_or_give_up(at, sentence)
      {:refused, sentence} -> given_up(at, sentence)
      {:error, {:cannot_adopt, sentences}} -> given_up(at, Enum.join(sentences, " "))
      {:error, reason} -> given_up(at, Infrastructure.refusal_message(reason))
    end
  end

  defp wait_or_give_up(at, sentence), do: if(away_too_long?(at), do: given_up(at, sentence), else: :wait)

  defp away_too_long?(%{deploy: deploy, now: now}) do
    {:ok, since, _offset} = DateTime.from_iso8601(deploy.stage_at)
    DateTime.diff(now, since) > @away_seconds
  end

  defp tunnel_token(_input, nil, _host), do: {:ok, []}

  defp tunnel_token(input, tunnel, host) do
    with {:ok, token} <- Cloudflare.tunnel_token(input, tunnel["account_id"], tunnel["id"]), do: {:ok, [{HostProjects.tunnel_secret(host.id), token}]}
  end

  # The record is marked only as it was read, its comment aside: marking it writes it whole.
  defp mark(input, record, %{deploy: %{plan: %{"address" => address}}, environment: environment} = at) do
    marked = Map.put(record, "comment", DeployPlan.record_comment(environment))

    with {:ok, records} <- Cloudflare.records(input, address["zone_id"], address["hostname"]) do
      case Enum.map(records, &Map.take(&1, Map.keys(marked))) do
        [^marked] -> :ok
        [^record] -> put_mark(input, address, marked, at)
        _changed -> {:refused, "The DNS record #{address["hostname"]} changed since it was read."}
      end
    end
  end

  defp put_mark(input, address, marked, at),
    do: HostTunnel.write_marking_unanswered(at, fn -> Cloudflare.mark_cname(input, address["zone_id"], marked, marked["comment"]) end)

  defp passwords(host, project, wanted) do
    with {:ok, passwords} <- HostReading.passwords(host.id, project, Map.new(wanted, &{&1, secret_file(&1)})),
         true <- Enum.all?(wanted, &(is_binary(passwords[&1]) and passwords[&1] != "")) do
      {:ok, Map.take(passwords, wanted)}
    else
      {:away, sentence} -> {:away, sentence}
      {:error, sentence} -> refuse(sentence)
      false -> refuse("The host did not give every password.")
    end
  end

  defp put_secrets(secrets) do
    Enum.reduce_while(secrets, :ok, fn {name, value}, :ok ->
      case Infrastructure.put_secret("application_secret", name, value) do
        {:ok, _id} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp adopted_deploy(%{environment: environment, revision: revision, host: host} = subject, %{facts: facts, address: address, app_project: app_project}, digest, %{by: by, now: now}) do
    upstream = upstream(address)
    connectors = connectors(facts.app)
    edge = Compose.edge_network()
    joins = for service <- connectors, do: %{"service" => service, "network" => edge}
    apps = services(running(facts.app)) -- connectors
    account = %{"account_id" => address.account_id, "domain_provider_account_id" => address.domain_provider_account_id}
    place = Map.merge(account, %{"hostname" => address.hostname, "zone_id" => address.zone_id})
    tunnel = Map.put(account, "id", address.tunnel_id)

    plan = %{
      "revision_id" => revision.id,
      "host_id" => host.id,
      "services" => apps,
      "data_services" => data_services(subject),
      "images" => for(container <- running(facts.app), container["service"] in apps, do: %{"service" => container["service"], "digest" => container["image"]}),
      "public" => %{"service" => upstream.service, "upstream" => upstream.url},
      "address" => place,
      "adopted" => %{
        "project" => app_project,
        "folder" => one_folder(facts.app["containers"]),
        "services" => apps ++ connectors,
        "joins" => [%{"service" => upstream.service, "network" => edge, "alias" => upstream.service} | joins],
        "memory_mb" => memory_mb(subject, facts.app)
      },
      "adopts" => %{
        "digest" => digest,
        "record" => address.record,
        "tunnel" => if(moved_to(host, address), do: nil, else: tunnel),
        "data" => %{
          "project" => facts.data["name"],
          "folder" => one_folder(facts.data["containers"]),
          "services" => data_services(subject),
          "memory_mb" => memory_mb(subject, facts.data)
        }
      }
    }

    Entity.new(
      Deploy,
      %{
        environment_id: environment.id,
        revision_id: revision.id,
        host_id: host.id,
        kind: "adopted",
        started_by: by,
        plan: plan,
        state: "running",
        stage: "adopt",
        stage_at: DateTime.to_iso8601(now),
        steps: [],
        cleanup: [],
        address: Map.merge(place, %{"record_id" => address.record["id"], "target" => address.record["content"]})
      },
      now
    )
  end

  defp taken_over(%{deploy: %{plan: %{"adopts" => adopts, "adopted" => app}} = deploy, environment: environment, host: host, now: now}) do
    {:ok, _deploy, _events} =
      Store.write(fn ->
        {:ok, live} = Store.update(Deploy, deploy.id, %{state: "live", stage: nil, finished_at: DateTime.to_iso8601(now)}, now)
        {:ok, _host} = Store.update(Host, host.id, if(adopts["tunnel"], do: %{tunnel: adopts["tunnel"]}, else: %{}), now)
        {:ok, _environment} = Store.update(Environment, environment.id, %{adopted_data: adopts["data"], applied_revision_id: deploy.revision_id}, now)
        :ok = Deploys.show(environment.id, now)
        {:ok, live, [event("infrastructure.environment_adopted", deploy, environment, now, %{project: app["project"]})]}
      end)

    {:ok, _id} = CommandStream.send(host.id, %{type: "environments.changed", host_id: host.id})
    :ended
  end

  # Nothing that serves changed: it is left as it was, and can be taken over again.
  defp given_up(%{deploy: deploy, environment: environment, now: now}, cause) do
    {:ok, _deploy, _events} =
      Store.write(fn ->
        {:ok, failed} = Store.update(Deploy, deploy.id, %{state: "failed", stage: nil, cause: cause, finished_at: DateTime.to_iso8601(now)}, now)
        :ok = Deploys.show(environment.id, now)
        {:ok, failed, [event("infrastructure.deploy_trouble", deploy, environment, now, %{deploy_state: "failed", cause: cause})]}
      end)

    :ended
  end

  defp event(type, deploy, environment, now, more) do
    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)
    payload = %{deploy_id: deploy.id, environment_id: environment.id, repository_id: environment.repository_id, name: environment.name, host_id: deploy.host_id}
    {:ok, event} = TicketEvents.build(repo_key, issue_id, type, Map.merge(payload, more), at: now)
    event
  end
end
