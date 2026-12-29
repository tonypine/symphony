defmodule SymphonyElixir.GitHubRunners.Disks do
  @moduledoc """
  A GitHub job's own disks on a Linux VM, its Docker's and its caches', as the VM's agent measured them and said once the runner
  ended: whether each was kept from the repository's last job in the place or made new, and what it held at the start, at most and
  at the end, in bytes and in files. They stay on the runner's row (`SymphonyElixir.Infrastructure.Runner`).

  The agent says which disk the job filled (`full`): the job had next to no room left on it at some time. It is never read from a
  job's log. A failed job that filled a disk failed for the disk (`SymphonyElixir.GitHubRunners.JobFailures`): Symphony has it run
  again, and it is no failure of the repository's code. An agent from before this says nothing of its disks, and a Mac's never does.
  """

  @names %{"docker" => "Docker disk", "cache" => "cache disk"}
  @moments ~w(start peak end)
  @use_fields ~w(used_bytes size_bytes used_inodes inodes)
  @most_text 300

  @typedoc "A disk as its runner's row keeps it: `name`, `size_bytes`, `reused`, `made_why`, `start`, `peak`, `end`, `full` and `problem`."
  @type disk :: %{String.t() => term()}

  @doc "The disks an agent's report lists of a runner; none from one that lists none. What does not read is left out."
  @spec read(term()) :: [disk()]
  def read(listed) when is_list(listed), do: for(%{"name" => name} = said when is_binary(name) <- listed, do: read_disk(said))
  def read(_none), do: []

  defp read_disk(said) do
    disk = %{
      "name" => String.slice(said["name"], 0, @most_text),
      "size_bytes" => if(count?(said["size_bytes"]), do: said["size_bytes"]),
      "reused" => said["reused"] == true,
      "full" => said["full"] == true
    }

    texts = for field <- ~w(made_why problem), is_binary(said[field]), into: %{}, do: {field, String.slice(said[field], 0, @most_text)}
    uses = for moment <- @moments, use = read_use(said[moment]), into: %{}, do: {moment, use}
    disk |> Map.merge(texts) |> Map.merge(uses)
  end

  defp read_use(%{} = said), do: if(Enum.all?(@use_fields, &count?(said[&1])), do: Map.take(said, @use_fields))
  defp read_use(_none), do: nil

  defp count?(value), do: is_integer(value) and value >= 0

  @doc "Which of `disks` the job filled, in words: \"The job's Docker disk was full: 17.0 of 17.0 GB.\" Nil when none, or with no disks."
  @spec describe_full([disk()] | nil) :: String.t() | nil
  def describe_full(disks) do
    case for(%{"full" => true} = disk <- disks || [], do: describe_full_disk(disk)) do
      [] -> nil
      sentences -> Enum.join(sentences, " ")
    end
  end

  defp describe_full_disk(%{"name" => name} = disk), do: "The job's #{Map.get(@names, name, name <> " disk")} was full#{describe_peak(disk["peak"])}."

  @doc "How much of its Docker disk the job used, in words; nil with no such disk measured."
  @spec describe_docker_use([disk()] | nil) :: String.t() | nil
  def describe_docker_use(disks) do
    case Enum.find(disks || [], &(&1["name"] == "docker")) do
      %{"start" => start, "peak" => peak} ->
        "Its Docker disk held #{gigabytes(start["used_bytes"])} GB as the job started and #{gigabytes(peak["used_bytes"])} of #{gigabytes(peak["size_bytes"])} GB at most."

      _not_measured ->
        nil
    end
  end

  defp describe_peak(nil), do: ""

  # Of its bytes and its files, the one that ran out.
  defp describe_peak(%{"used_bytes" => used_bytes, "size_bytes" => size_bytes, "used_inodes" => used_inodes, "inodes" => inodes}) do
    if share(used_inodes, inodes) > share(used_bytes, size_bytes),
      do: ": #{used_inodes} of the #{inodes} files it can hold",
      else: ": #{gigabytes(used_bytes)} of #{gigabytes(size_bytes)} GB"
  end

  defp share(_used, 0), do: 0
  defp share(used, size), do: used / size

  defp gigabytes(bytes), do: :erlang.float_to_binary(bytes / 1_073_741_824, decimals: 1)

  @doc "`disks` as fields of a log line, each after a space: \"\" for none."
  @spec format_log_fields([disk()] | nil) :: String.t()
  def format_log_fields(disks) do
    for %{"name" => name} = disk <- disks || [], {field, value} <- list_log_fields(disk), into: "", do: " #{name}_disk_#{field}=#{value}"
  end

  defp list_log_fields(disk) do
    size = if disk["size_bytes"], do: [size_gb: gigabytes(disk["size_bytes"])], else: []

    uses =
      for moment <- @moments,
          use = disk[moment],
          {what, value} <- [gb: gigabytes(use["used_bytes"]), files: use["used_inodes"]],
          do: {"#{moment}_#{what}", value}

    texts = for field <- ~w(made_why problem), text = disk[field], do: {field, inspect(text)}
    size ++ [reused: disk["reused"], full: disk["full"]] ++ uses ++ texts
  end
end
