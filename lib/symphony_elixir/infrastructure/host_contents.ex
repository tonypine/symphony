defmodule SymphonyElixir.Infrastructure.HostContents do
  @moduledoc """
  What lives on a host VM, and so what a recreate of it erases for good (`erasure/2`): the containers and
  volumes its agent reports, whoever started them (`contents`, kept in the host's `last_report`), and the
  environments Symphony has on it. A ticket's sandbox is named apart: a recreate ends its run as lost, and
  its ticket goes on.

  Three answers, never a guess:

  - `"nothing"`: the agent said so within the last 15 minutes, or no agent ever ran on the VM as it is now
    (`new?` in the facts), so nothing was put there;
  - `"something"`: named, a line for each Compose project;
  - `"unknown"`: the agent never said, said it too long ago or could not read it (`cause`), or the VM is
    another pairing's.

  A person confirms an erasure by its `digest`, which changes with what the VM holds: a confirmation is of
  what was shown and of nothing else.
  """

  alias SymphonyElixir.Infrastructure.{Compose, Entity}

  # How old the agent's word on what lives on the host may be. A silent VM is restarted, then recreated,
  # within 10 minutes of its last report; past this, someone may have put something there since.
  @known_for_seconds 15 * 60

  @typedoc "What a recreate erases: the words a person reads, and the digest that confirms them."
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
  it, how many tickets' sandboxes it holds, and when it is asked (`at`).
  """
  @type facts :: %{
          machine_id: String.t(),
          machine: String.t(),
          new?: boolean(),
          foreign: term(),
          environments: [Entity.record()],
          sandboxes: non_neg_integer(),
          at: DateTime.t()
        }

  @doc """
  What a report taken at `now` says lives on its host (`contents`), as `last_report` keeps it: dated by
  Symphony's clock (`age_seconds` is how long before the report the agent read it). Nil when it says
  nothing that reads.
  """
  @spec read_report(term(), DateTime.t()) :: map() | nil
  def read_report(%{"error" => error}, _now) when is_binary(error) and error != "", do: %{"error" => error}

  def read_report(%{"projects" => projects} = contents, now) when is_list(projects) do
    age = Map.get(contents, "age_seconds", 0)

    if is_integer(age) and age >= 0 and Enum.all?(projects, &project?/1) do
      read_at = now |> DateTime.add(-age) |> DateTime.to_iso8601()
      %{"projects" => Enum.map(projects, &Map.take(&1, ~w(name containers volumes))), "read_at" => read_at}
    end
  end

  def read_report(_contents, _now), do: nil

  defp project?(%{"name" => name, "containers" => containers} = project) when is_binary(name) and is_integer(containers) do
    volumes = Map.get(project, "volumes", [])
    is_list(volumes) and Enum.all?(volumes, &is_binary/1)
  end

  defp project?(_project), do: false

  @doc """
  What a recreate of host VM `host` erases, by what its agent last reported and `facts`. A VM Symphony has no
  host of yet is named all the same.
  """
  @spec erasure(%{required(:name) => String.t(), optional(atom()) => term()}, facts()) :: erasure()
  def erasure(host, facts) do
    {holds, lines, cause} = held(Map.get(host, :last_report) || %{}, facts)
    question = if holds == "nothing", do: "Recreate", else: "Erase"

    %{
      holds: holds,
      title: "#{question} #{host.name} on #{facts.machine}?",
      message: message(holds, lines, facts.sandboxes),
      digest: digest({facts.machine_id, holds, lines, facts.foreign}),
      cause: cause
    }
  end

  @doc "An erasure in one text, for a record, a refusal or a log: its title and what it says."
  @spec text(erasure()) :: String.t()
  def text(%{title: title, message: message, cause: cause}), do: [title, message, cause] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join("\n")

  defp held(_last_report, %{foreign: foreign}) when foreign != nil, do: {"unknown", [], "It was not made for this machine's pairing."}
  defp held(_last_report, %{new?: true}), do: {"nothing", [], nil}

  defp held(%{"contents" => %{"error" => error}}, _facts), do: {"unknown", [], error}

  defp held(%{"contents" => %{"projects" => projects, "read_at" => read_at}}, facts) do
    if known_for_seconds(read_at, facts.at) <= @known_for_seconds do
      case lines(projects, facts.environments) do
        [] -> {"nothing", [], nil}
        lines -> {"something", lines, nil}
      end
    else
      {"unknown", [], "Its agent last said at #{read_at}."}
    end
  end

  defp held(_last_report, _facts), do: {"unknown", [], "Its agent has not said."}

  defp known_for_seconds(read_at, at) do
    {:ok, read_at, _offset} = DateTime.from_iso8601(read_at)
    DateTime.diff(at, read_at)
  end

  # An environment not deployed yet has no container to count.
  defp lines(projects, environments) do
    names = Enum.map(projects, & &1["name"])
    saved = for environment <- environments, name = Compose.project_name(environment.repository_id, environment.name), name not in names, do: name
    Enum.map(projects, &line/1) ++ Enum.sort(saved)
  end

  defp line(%{"name" => name, "containers" => containers} = project) do
    volumes = length(project["volumes"] || [])
    counts = for {count, what} <- [{containers, "container"}, {volumes, "volume"}], count > 0, do: "#{count} #{what}#{if count > 1, do: "s"}"
    if counts == [], do: name, else: "#{name}: #{Enum.join(counts, ", ")}"
  end

  defp message("nothing", _lines, 0), do: ""
  defp message("nothing", _lines, _sandboxes), do: "Sandboxes of tickets are deleted."
  defp message("unknown", _lines, _sandboxes), do: "Symphony can't tell what is on this VM. Everything on it is deleted, data included."

  defp message("something", lines, sandboxes) do
    listed = Enum.join(["Everything on this VM is deleted, data included:" | lines], "\n")
    if sandboxes == 0, do: listed, else: listed <> "\n\nSandboxes of tickets are deleted too."
  end

  defp digest(term), do: :sha256 |> :crypto.hash(:erlang.term_to_binary(term, [:deterministic])) |> Base.encode16(case: :lower)
end
