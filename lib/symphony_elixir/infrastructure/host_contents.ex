defmodule SymphonyElixir.Infrastructure.HostContents do
  @moduledoc """
  What lives on a host VM, and so what a recreate of it erases for good (`erasure/2`): the containers and
  volumes its agent reports, whoever started them (`contents`, kept in the host's `last_report`), and the
  environments Symphony has on it. A ticket's sandbox is named apart: a recreate ends its run as lost, and
  its ticket goes on. A GitHub job's container, disks and caches hold nothing: the job runs again.

  Three answers, never a guess:

  - `"nothing"`: the agent said so within the last 15 minutes, or no agent ever ran on the VM as it is now
    (`new?` in the facts), so nothing was put there. A Mac's VM with no docker holds nothing as long as its
    agent never reported a container or a volume there;
  - `"something"`: named, a line for each Compose project;
  - `"unknown"`: the agent never said, said it too long ago or could not read it (`cause`), or the VM is
    another pairing's. What was last known is named all the same, with its time: a report that can't say
    keeps it (`keep/2`).

  A person confirms an erasure by its `digest`, which changes with what the VM holds, each volume by name: a
  confirmation is of what was shown and of nothing else.

  Deleting a VM for good erases the same, and says besides which tickets' work goes with it (`deletion/2`).

  Stopping a VM erases nothing and takes the same offline (`outage/2`): said and confirmed the same way, with a digest of
  its own, so the one never confirms the other.
  """

  alias SymphonyElixir.Infrastructure.{Compose, Entity}

  # How old the agent's word on what lives on the host may be. A silent VM is restarted, then recreated,
  # within 10 minutes of its last report; past this, someone may have put something there since.
  @known_for_seconds 15 * 60
  # What the agent names a GitHub job's container and its volumes by (`githubrunner/containers.go`).
  @github_job_prefix "symphony-github-"
  # What a clock may be set back by without a time it gave earlier reading as one to come.
  @clock_seconds 60

  @typedoc "What a recreate erases, or a stop takes offline: the words a person reads, and the digest that confirms them."
  @type erasure :: %{
          holds: String.t(),
          title: String.t(),
          message: String.t(),
          digest: String.t(),
          cause: String.t() | nil
        }

  @typedoc """
  What is known of a host VM beside its record: its machine's id and name, whether it is `new?` (no agent ever ran
  on it), `foreign` (the owner its notes name when that is not its machine, else nil), the environments on
  it, how many tickets' sandboxes it holds, when it is asked for (`at`: a person's recreate is what it was when
  they confirmed it) and the time now.
  """
  @type facts :: %{
          machine_id: String.t(),
          machine: String.t(),
          new?: boolean(),
          foreign: term(),
          environments: [Entity.record()],
          sandboxes: non_neg_integer(),
          at: DateTime.t(),
          now: DateTime.t()
        }

  @typedoc "What deleting a host VM asks a person: the words they read, the digest that confirms them, and why it can't be deleted now (`refused`, nil when it can)."
  @type deletion :: %{title: String.t(), message: String.t(), digest: String.t(), refused: String.t() | nil}

  @doc """
  What a report taken at `now` says lives on its host (`contents`), as `last_report` keeps it: dated by
  Symphony's clock (`age_seconds` is how long before the report the agent read it). Nil when it says
  nothing that reads.
  """
  @spec read_report(term(), DateTime.t()) :: map() | nil
  def read_report(%{"error" => error}, _now) when is_binary(error) and error != "", do: %{"error" => error}

  def read_report(%{"no_docker" => true}, now), do: %{"no_docker" => true, "read_at" => DateTime.to_iso8601(now)}

  def read_report(%{"projects" => projects} = contents, now) when is_list(projects) do
    age = Map.get(contents, "age_seconds", 0)

    if is_integer(age) and age >= 0 and Enum.all?(projects, &project?/1) do
      read_at = now |> DateTime.add(-age) |> DateTime.to_iso8601()
      %{"projects" => for(project <- projects, not connector?(project), not github_job?(project), do: Map.take(project, ~w(name containers volumes))), "read_at" => read_at}
    end
  end

  def read_report(_contents, _now), do: nil

  # Symphony's own connector to Cloudflare holds nothing: the host's manifest makes it again.
  defp connector?(project), do: project["name"] == Compose.edge_network() and project["volumes"] in [nil, []]

  defp github_job?(project), do: String.starts_with?(project["name"], @github_job_prefix)

  defp project?(%{"name" => name, "containers" => containers} = project) when is_binary(name) and is_integer(containers) do
    volumes = Map.get(project, "volumes", [])
    is_list(volumes) and Enum.all?(volumes, &is_binary/1)
  end

  defp project?(_project), do: false

  @doc """
  What a host's `last_report` keeps of `reported` (`read_report/2`) after `previous`: a report that can't say
  what lives there leaves what was last known (`last_known`), and one that ever held something stays so
  (`held_once`).
  """
  @spec keep(map() | nil, map() | nil) :: map() | nil
  def keep(previous, reported) do
    known = last_known(previous)
    held_once? = match?(%{"held_once" => true}, previous) or holds?(known) or holds?(reported)

    case reported do
      %{"no_docker" => true, "read_at" => read_at} when not held_once? -> %{"projects" => [], "read_at" => read_at}
      %{"no_docker" => true} -> %{"error" => "Docker is no longer on it."} |> put_present("last_known", known)
      %{"error" => _error} -> put_present(reported, "last_known", known)
      nil when known == nil -> nil
      nil -> %{"last_known" => known}
      projects -> projects
    end
    |> put_held_once(held_once?)
  end

  defp last_known(%{"projects" => projects, "read_at" => read_at}), do: %{"projects" => projects, "read_at" => read_at}
  defp last_known(%{"last_known" => known}), do: known
  defp last_known(_contents), do: nil

  defp holds?(%{"projects" => [_ | _]}), do: true
  defp holds?(_contents), do: false

  defp put_held_once(%{} = contents, true), do: Map.put(contents, "held_once", true)
  defp put_held_once(contents, _held_once?), do: contents

  defp put_present(contents, _key, nil), do: contents
  defp put_present(contents, key, value), do: Map.put(contents, key, value)

  @doc """
  What a recreate of host VM `host` erases, by what its agent last reported and `facts`. A VM Symphony has no
  host of yet is named all the same.
  """
  @spec erasure(%{required(:name) => String.t(), optional(atom()) => term()}, facts()) :: erasure()
  def erasure(host, facts) do
    {holds, known, cause} = held((Map.get(host, :last_report) || %{})["contents"], facts)
    question = if holds == "nothing", do: "Recreate", else: "Erase"

    %{
      holds: holds,
      title: "#{question} #{host.name} on #{facts.machine}?",
      message: message(holds, known, facts),
      digest: digest(holds, known, facts),
      cause: cause
    }
  end

  @doc "What stopping host VM `host` takes offline, by what its agent last reported and `facts`."
  @spec outage(%{required(:name) => String.t(), optional(atom()) => term()}, facts()) :: erasure()
  def outage(host, facts) do
    {holds, known, cause} = held((Map.get(host, :last_report) || %{})["contents"], facts)

    %{
      holds: holds,
      title: "Stop #{host.name} on #{facts.machine}?",
      message: outage_message(holds, known, facts),
      digest: digest({:stop, holds}, known, facts),
      cause: cause
    }
  end

  @doc "What deleting host VM `host` for good erases, by what its agent last reported, `facts` and the `tickets` that worked on it."
  @spec deletion(%{required(:name) => String.t(), optional(atom()) => term()}, map()) :: deletion()
  def deletion(host, %{tickets: tickets} = facts) do
    {holds, known, _cause} = held((Map.get(host, :last_report) || %{})["contents"], facts)

    %{
      title: "Delete #{host.name} on #{facts.machine}?",
      message: Enum.join([deletion_message(holds, known, facts) | unpushed(tickets)], "\n\n"),
      digest: digest({:delete, holds, Enum.sort(tickets)}, known, facts),
      refused: nil
    }
  end

  defp deletion_message("nothing", _known, _facts), do: "The VM and its disk are deleted."

  defp deletion_message(_not_known, known, facts) do
    unknown = "Symphony can't tell what is on this VM. The VM and its disk are deleted, data included."

    case {known, lines(known, facts.environments)} do
      {nil, _names} -> unknown
      {%{"read_at" => read_at}, []} -> unknown <> "\n\nLast known, #{time(read_at)}: nothing."
      {%{"read_at" => read_at}, lines} -> Enum.join([unknown, "", "Last known, #{time(read_at)}:" | lines], "\n")
    end
  end

  defp unpushed([]), do: []
  defp unpushed(tickets), do: ["What these tickets did on it and never pushed is deleted with it: #{tickets |> Enum.sort() |> Enum.join(", ")}."]

  @doc "What `host`'s agent last said lives on it, with the `environments` Symphony has there: a line for each."
  @spec listed(map(), [Entity.record()]) :: String.t()
  def listed(host, environments), do: (Map.get(host, :last_report) || %{})["contents"] |> last_known() |> lines(environments) |> Enum.join("\n")

  defp outage_message("nothing", _known, _facts), do: ""
  defp outage_message("something", known, facts), do: Enum.join(["These go offline until it starts again:" | lines(known, facts.environments)], "\n")

  defp outage_message("unknown", known, facts) do
    unknown = "Symphony can't tell what is on this VM. Everything on it goes offline until it starts again."
    lines = lines(known, facts.environments)
    if lines == [], do: unknown, else: Enum.join([unknown, "", "Last known:" | lines], "\n")
  end

  @doc "An erasure in one text, for a record, a refusal or a log: its title and what it says."
  @spec text(erasure()) :: String.t()
  def text(%{title: title, message: message, cause: cause}), do: [title, message, cause] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join("\n")

  # What it holds, the contents that say so or were last known, and why they are not known now. What the agent
  # said of the VM always wins over its being new.
  defp held(_contents, %{foreign: foreign}) when foreign != nil, do: {"unknown", nil, "It was not made for this machine's pairing."}

  defp held(%{"projects" => projects, "read_at" => read_at} = contents, facts) do
    cond do
      not current?(read_at, facts) -> {"unknown", contents, "Its agent last said at #{read_at}."}
      projects == [] and facts.environments == [] -> {"nothing", contents, nil}
      true -> {"something", contents, nil}
    end
  end

  defp held(nil, %{new?: true}), do: {"nothing", nil, nil}
  defp held(contents, _facts), do: {"unknown", last_known(contents), (contents || %{})["error"] || "Its agent has not said."}

  # A time to come says nothing of how old it is: a clock was wrong then or is now.
  defp current?(read_at, facts) do
    {:ok, read_at, _offset} = DateTime.from_iso8601(read_at)
    DateTime.diff(facts.at, read_at) <= @known_for_seconds and DateTime.diff(facts.now, read_at) >= -@clock_seconds
  end

  # An environment not deployed yet has no container to count.
  defp lines(known, environments) do
    projects = projects(known)
    names = Enum.map(projects, & &1["name"])
    Enum.map(projects, &line/1) ++ (environments |> environment_names() |> Enum.reject(&(&1 in names)))
  end

  defp projects(known), do: (known || %{})["projects"] || []
  defp environment_names(environments), do: environments |> Enum.map(&Compose.project_name(&1.repository_id, &1.name)) |> Enum.sort()

  defp line(%{"name" => name, "containers" => containers} = project) do
    volumes = length(project["volumes"] || [])
    counts = for {count, what} <- [{containers, "container"}, {volumes, "volume"}], count > 0, do: "#{count} #{what}#{if count > 1, do: "s"}"
    if counts == [], do: name, else: "#{name}: #{Enum.join(counts, ", ")}"
  end

  defp message("nothing", _known, %{sandboxes: 0}), do: ""
  defp message("nothing", _known, _facts), do: "Sandboxes of tickets are deleted."

  defp message("unknown", known, facts) do
    unknown = "Symphony can't tell what is on this VM. Everything on it is deleted, data included."

    case {known, lines(known, facts.environments)} do
      {nil, []} -> unknown
      {nil, names} -> Enum.join([unknown, "", "Environments Symphony has on it:" | names], "\n")
      {%{"read_at" => read_at}, []} -> unknown <> "\n\nLast known, #{time(read_at)}: nothing."
      {%{"read_at" => read_at}, lines} -> Enum.join([unknown, "", "Last known, #{time(read_at)}:" | lines], "\n")
    end
  end

  defp message("something", known, facts) do
    listed = Enum.join(["Everything on this VM is deleted, data included:" | lines(known, facts.environments)], "\n")
    if facts.sandboxes == 0, do: listed, else: listed <> "\n\nSandboxes of tickets are deleted too."
  end

  defp time(iso) do
    {:ok, at, _offset} = DateTime.from_iso8601(iso)
    Calendar.strftime(at, "%-d %b %Y, %H:%M UTC")
  end

  # When it was last known is part of what was shown only while it is not known now.
  defp digest(asked, known, facts) do
    holds = if is_tuple(asked), do: elem(asked, 1), else: asked
    projects = for project <- projects(known), do: {project["name"], project["containers"], Enum.sort(project["volumes"] || [])}
    known_at = if holds == "unknown", do: (known || %{})["read_at"]
    shown = {facts.machine_id, asked, Enum.sort(projects), environment_names(facts.environments), facts.foreign, known_at}
    :sha256 |> :crypto.hash(:erlang.term_to_binary(shown, [:deterministic])) |> Base.encode16(case: :lower)
  end
end
