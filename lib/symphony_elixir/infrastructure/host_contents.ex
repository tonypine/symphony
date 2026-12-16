defmodule SymphonyElixir.Infrastructure.HostContents do
  @moduledoc """
  What lives on a host beside the runs Symphony puts there, and so what a recreate of it erases for
  good: the environments Symphony has on it, and the containers and volumes its agent reports, whoever
  started them (`contents`, kept in the host's `last_report`). A run's sandbox is not among them: a
  recreate ends its run as lost, and its ticket goes on.

  The last report counts however old: a silent host is the one a recreate is asked for. A host whose agent
  has not said what lives on it is not an empty one, unless it never enrolled: nothing was put on that one.
  """

  alias SymphonyElixir.Infrastructure.{Compose, Entity}

  @doc "What a report says lives on its host (`contents`), as `last_report` keeps it; nil when it says nothing that reads."
  @spec read_report(term()) :: map() | nil
  def read_report(%{"error" => error}) when is_binary(error) and error != "", do: %{"error" => error}

  def read_report(%{"projects" => projects}) when is_list(projects) do
    if Enum.all?(projects, &project?/1), do: %{"projects" => Enum.map(projects, &Map.take(&1, ~w(name containers volumes)))}
  end

  def read_report(_contents), do: nil

  defp project?(%{"name" => name, "containers" => containers} = project) when is_binary(name) and is_integer(containers) do
    volumes = Map.get(project, "volumes", [])
    is_list(volumes) and Enum.all?(volumes, &is_binary/1)
  end

  defp project?(_project), do: false

  @doc """
  The sentence that says what a recreate of `host`, with `environments` on it, erases; nil when nothing
  lives on it.
  """
  @spec recreate_erases(Entity.record(), [Entity.record()]) :: String.t() | nil
  def recreate_erases(host, environments), do: if(Map.get(host, :enrolled_at), do: erases(host, environments))

  defp erases(host, environments) do
    contents = get_in(Map.get(host, :last_report) || %{}, ["contents"])
    reported = (contents || %{})["projects"] || []
    names = Enum.map(reported, & &1["name"])
    saved = for environment <- environments, name = Compose.project_name(environment.repository_id, environment.name), name not in names, do: name

    case Enum.map(reported, &described/1) ++ Enum.sort(saved) do
      [] when is_map_key(contents, "projects") -> nil
      [] -> "#{host.name} may hold an environment's data: its agent has not said what lives on it. A recreate erases all of it."
      held -> "#{host.name} holds #{listed(held)}. A recreate erases all of it, data included."
    end
  end

  defp described(%{"name" => name, "containers" => containers} = project) do
    volumes = length(project["volumes"] || [])
    counts = for {count, what} <- [{containers, "container"}, {volumes, "volume"}], count > 0, do: "#{count} #{what}#{if count > 1, do: "s"}"
    "#{name} (#{Enum.join(counts, ", ")})"
  end

  defp listed([one]), do: one
  defp listed(several), do: Enum.join(Enum.drop(several, -1), ", ") <> " and " <> List.last(several)
end
