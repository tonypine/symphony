defmodule SymphonyElixir.Infrastructure.Adoption do
  @moduledoc """
  Takes over a site a person put up on a host by hand, with no moment of downtime and its data where it is.

  The site is two Compose projects on the environment's host: its data's, named as Symphony would name the
  environment's own (`<repository>-<environment>`), and its app's, which a person names. Its address reaches it
  through a Cloudflare tunnel whose connector is in the app's project.

  `read/2` says what would be taken over and what would change, and changes nothing: not the host, not Cloudflare,
  not Symphony's store. Its `digest` is of all it found. `adopt/3` needs that digest, reads again and refuses when
  anything is different. Then:

  - the data's containers, volumes and files stay as they are, kept up by the host's agent;
  - its passwords are copied from the host's files to Symphony's secret store, and its tunnel's token;
  - Symphony's connector runs beside the person's, both able to reach the app;
  - the DNS record is marked as Symphony's, its content unchanged;
  - the app is a deploy of the kind `adopted`, live, which the first real deploy replaces. Only then are its
    containers and networks removed, never a volume or a file.
  """

  alias SymphonyElixir.Infrastructure

  alias SymphonyElixir.Infrastructure.{
    CommandStream,
    Compose,
    Deploy,
    DeployPlan,
    Deploys,
    Entity,
    Environment,
    EnvironmentRevision,
    Host,
    HostProjects,
    HostReading,
    Store
  }

  alias SymphonyElixir.Infrastructure.Drivers.Cloudflare
  alias SymphonyElixir.TicketEvents

  @connector_image "cloudflare/cloudflared"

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
         {:ok, found} <- look(subject, app_project),
         do: {:ok, reading(subject, found)}
  end

  @doc "Adopts what `read/2` read, when `confirmed` is its digest and nothing changed since. `by` is who asked."
  @spec adopt(String.t(), String.t(), %{confirmed: String.t(), by: String.t() | nil}) :: {:ok, Deploys.deploy()} | {:error, term()}
  def adopt(environment_id, app_project, %{confirmed: confirmed, by: by}) do
    with {:ok, subject} <- subject(environment_id),
         {:ok, found} <- look(subject, app_project),
         %{blocked: [], digest: ^confirmed} <- reading(subject, found) do
      take_over(subject, found, by)
    else
      %{blocked: [_ | _] = sentences} -> {:error, {:cannot_adopt, sentences}}
      %{blocked: []} -> {:error, {:cannot_adopt, ["What is there changed since it was read: read it again."]}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp subject(environment_id) do
    Store.read(fn ->
      with %{} = environment <- Store.get(Environment, environment_id) || {:error, {:not_found, environment_id}},
           %{} = revision <- (environment.current_revision_id && Store.get(EnvironmentRevision, environment.current_revision_id)) || refuse("Save the environment first."),
           %{} = host <- Store.get(Host, environment.host_id) || refuse("The environment's host is gone: choose another."),
           [] <- Enum.reject(Deploys.of_environment(environment_id), &(&1.state == "failed")) do
        {:ok, %{environment: environment, revision: revision, host: host, data_project: Compose.project_name(environment.repository_id, environment.name)}}
      else
        {:error, reason} -> {:error, reason}
        _deployed -> refuse("The environment is deployed already.")
      end
    end)
  end

  defp refuse(sentence), do: {:error, {:cannot_adopt, [sentence]}}

  # Looking: the host first, then Cloudflare, each only read.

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

  defp address(%{revision: revision}) when revision.domain in [nil, %{}], do: refuse("The environment has no address.")

  defp address(%{revision: %{domain: domain}}) do
    hostname = domain["name"] |> to_string() |> String.trim() |> String.downcase()

    with {:ok, input} <- Infrastructure.domain_account_access(domain["domain_provider_account_id"]),
         {:ok, zone} <- Cloudflare.zone_of(input, hostname),
         {:ok, records} <- Cloudflare.records(input, zone.zone_id, hostname),
         {:ok, record, tunnel_id} <- tunnel_record(records, hostname),
         {:ok, ingress} <- Cloudflare.ingress(input, zone.account_id, tunnel_id) do
      {:ok,
       %{
         hostname: hostname,
         zone_id: zone.zone_id,
         account_id: zone.account_id,
         domain_provider_account_id: domain["domain_provider_account_id"],
         record: Map.take(record, ["id", "name", "type", "content", "proxied", "ttl", "comment"]),
         tunnel_id: tunnel_id,
         ingress: ingress
       }}
    else
      {:refused, sentence} -> refuse(sentence)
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
    upstream = upstream(address)
    volumes = facts.data["volumes"]

    %{
      adopts:
        for(container <- facts.data["containers"], do: "#{container["service"]} in #{facts.data["name"]} (#{container["image"]}, #{state(container)})") ++
          Enum.map(volumes, &"volume #{&1}") ++
          for(container <- running(facts.app), do: "#{container["service"]} in #{app_project} (#{short(container["image"])}, #{state(container)})") ++
          ["tunnel #{address.tunnel_id}", "DNS record #{address.hostname}, to that tunnel"],
      changes: [
        "#{Enum.map_join(data_services(subject), " and ", &password_name(subject.environment, &1))} are copied from the host's files to Symphony's secrets.",
        "#{Enum.join(joining(facts.app, upstream), " and ")} of #{app_project} join the network #{Compose.edge_network()}, and Symphony's own connector starts beside them.",
        "The comment of the DNS record #{address.hostname} becomes \"#{DeployPlan.record_comment(subject.environment)}\". It points where it did.",
        "Once the first deploy is live, the containers and networks of #{app_project} are removed."
      ],
      stays: ["No container of #{facts.data["name"]} is restarted or made again.", "Every volume, and every file in #{folders(facts)}."],
      blocked: blocked,
      digest: digest(subject, found)
    }
  end

  # A container's state is part of it, its start is not: a restart in between changes nothing taken over.
  defp digest(subject, %{facts: facts, address: address, app_project: app_project}) do
    projects = for project <- [facts.data, facts.app], do: Map.update!(project, "containers", &Enum.map(&1, fn container -> Map.drop(container, ["started_at", "health"]) end))
    seen = {subject.environment.id, subject.revision.id, subject.host.id, app_project, projects, address}
    :sha256 |> :crypto.hash(:erlang.term_to_binary(seen, [:deterministic])) |> Base.encode16(case: :lower)
  end

  defp blocked(%{host: host} = subject, %{facts: facts, address: address, app_project: app_project}) do
    upstream = upstream(address)
    wanted = data_services(subject)
    data = facts.data["containers"]
    connectors = Enum.filter(running(facts.app), &String.starts_with?(&1["image"], @connector_image))

    [
      {data == [], "There is no project #{facts.data["name"]} on #{host.name}."},
      {running(facts.app) == [], "Nothing of the project #{app_project} runs on #{host.name}."},
      {wanted == [], "The environment has no data service on."},
      {one_folder(data) == nil and data != [], "The containers of #{facts.data["name"]} were not started from one folder."},
      {one_folder(facts.app["containers"]) == nil and facts.app["containers"] != [], "The containers of #{app_project} were not started from one folder."},
      {upstream == nil, "The tunnel has no rule that sends #{address.hostname} to a service over HTTP."},
      {upstream != nil and upstream.service not in services(running(facts.app)), "The tunnel sends #{address.hostname} to #{upstream && upstream.service}, which #{app_project} does not run."},
      {connectors == [], "#{app_project} runs no connector of the tunnel."},
      {other_hostnames(address) != [], "The tunnel also serves #{Enum.join(other_hostnames(address), ", ")}, which Symphony would cut off."},
      {match?(%{"id" => id} when id != address.tunnel_id, HostProjects.tunnel(host)), "#{host.name} has another tunnel already."}
      | for service <- wanted do
          {not Enum.any?(data, &(&1["service"] == service and &1["state"] == "running" and secret_file(service) in &1["secrets"])),
           "#{service} does not run in #{facts.data["name"]} with its password in the file /run/secrets/#{secret_file(service)}."}
        end
    ]
    |> Enum.flat_map(fn {blocks?, sentence} -> if blocks?, do: [sentence], else: [] end)
  end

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
    Enum.filter(Enum.sort(Compose.rendered_services()), &(&1 in on))
  end

  defp secret_file(service), do: "#{service}_password"
  defp password_name(environment, service), do: "#{environment.repository_id}/#{environment.name}/#{String.upcase(service)}_PASSWORD"

  # Taking over: what can be refused comes first, and changes nothing that serves.

  defp take_over(%{environment: environment, host: host} = subject, %{facts: facts, address: address} = found, by) do
    wanted = data_services(subject)

    with {:ok, passwords} <- passwords(host, facts.data["name"], wanted),
         {:ok, input} <- Infrastructure.domain_account_access(address.domain_provider_account_id),
         {:ok, token} <- Cloudflare.tunnel_token(input, address.account_id, address.tunnel_id),
         :ok <- put_secrets([{HostProjects.tunnel_secret(host.id), token} | for(service <- wanted, do: {password_name(environment, service), passwords[service]})]),
         :ok <- Cloudflare.mark_cname(input, address.zone_id, address.record, DeployPlan.record_comment(environment)),
         {:ok, deploy, _events} <- Store.write(fn -> insert(subject, found, by, DateTime.utc_now()) end) do
      {:ok, _id} = CommandStream.send(host.id, %{type: "environments.changed", host_id: host.id})
      {:ok, deploy}
    else
      {:refused, sentence} -> refuse(sentence)
      {:error, reason} -> {:error, reason}
    end
  end

  defp passwords(host, project, wanted) do
    with {:ok, passwords} <- HostReading.passwords(host.id, project, Map.new(wanted, &{&1, secret_file(&1)})),
         true <- Enum.all?(wanted, &(is_binary(passwords[&1]) and passwords[&1] != "")) do
      {:ok, passwords}
    else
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

  defp insert(%{environment: environment, revision: revision, host: host} = subject, %{facts: facts, address: address, app_project: app_project}, by, now) do
    upstream = upstream(address)
    connectors = services(Enum.filter(running(facts.app), &String.starts_with?(&1["image"], @connector_image)))
    edge = Compose.edge_network()
    joins = for service <- connectors, do: %{"service" => service, "network" => edge}
    apps = services(running(facts.app)) -- connectors
    place = Map.take(address, [:hostname, :zone_id, :account_id, :domain_provider_account_id])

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
        "joins" => [%{"service" => upstream.service, "network" => edge, "alias" => upstream.service} | joins]
      }
    }

    deploy =
      Entity.new(
        Deploy,
        %{
          environment_id: environment.id,
          revision_id: revision.id,
          host_id: host.id,
          kind: "adopted",
          started_by: by,
          plan: plan,
          state: "live",
          steps: [],
          cleanup: [],
          address: Map.merge(place, %{"record_id" => address.record["id"], "target" => address.record["content"]}),
          finished_at: DateTime.to_iso8601(now)
        },
        now
      )

    data = %{"project" => facts.data["name"], "folder" => one_folder(facts.data["containers"]), "services" => data_services(subject)}
    tunnel = %{"id" => address.tunnel_id, "account_id" => address.account_id, "domain_provider_account_id" => address.domain_provider_account_id}

    :ok = Store.insert(Deploy, deploy)
    {:ok, _host} = Store.update(Host, host.id, %{tunnel: tunnel}, now)
    {:ok, _environment} = Store.update(Environment, environment.id, %{adopted_data: data, applied_revision_id: revision.id, status: "live", cause: nil, steps: nil}, now)
    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)
    payload = %{deploy_id: deploy.id, environment_id: environment.id, repository_id: environment.repository_id, name: environment.name, host_id: host.id, project: app_project}
    {:ok, event} = TicketEvents.build(repo_key, issue_id, "infrastructure.environment_adopted", payload, at: now)
    {:ok, deploy, [event]}
  end
end
