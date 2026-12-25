defmodule SymphonyElixir.GitHubRunners.Disks do
  @moduledoc """
  A GitHub job's own disks on a Linux VM, its Docker's and its caches', as the VM's agent measured them and said once the runner
  ended: whether each was kept from the repository's last job in the place or made new, and what it held at the start, at most and
  at the end, in bytes and in files. They stay on the runner's row (`SymphonyElixir.Infrastructure.Runner`).

  The agent says which disk the job filled (`full`): the job had next to no room left on it at some time. It is never read from a
  job's log. A failed job that filled a disk failed for the disk: `SymphonyElixir.GitHubRunners.Reruns` has it run again, and
  `SymphonyElixir.MainWorkflows` files no fix ticket for it. An agent from before this says nothing of its disks, and a Mac's never does.
  """

  require Logger

  alias SymphonyElixir.GitHubRunners.Runners
  alias SymphonyElixir.Infrastructure.Entity
  alias SymphonyElixirWeb.ObservabilityPubSub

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

  @doc """
  What `describe_full/1` says of each runner of `runner_ids` whose job filled a disk, by the runner's id. GitHub may say that a
  job failed just before the VM says how its runner ended: a runner that has not ended is waited for, by the notice of its change,
  `timeout_ms` at most. An id that is no runner of Symphony's has none.
  """
  @spec find_full([String.t()], non_neg_integer()) :: %{String.t() => String.t()}
  def find_full([], _timeout_ms), do: %{}

  def find_full(runner_ids, timeout_ms) do
    # Before the first read: an end written between the two is then heard.
    :ok = ObservabilityPubSub.subscribe_ticket_events()
    runners = await_ended(runner_ids, System.monotonic_time(:millisecond) + timeout_ms)
    :ok = ObservabilityPubSub.unsubscribe_ticket_events()
    for runner <- runners, full = describe_full(runner[:disks]), into: %{}, do: {runner.id, full}
  end

  @spec await_ended([String.t()], integer()) :: [Entity.record()]
  defp await_ended(runner_ids, until_ms) do
    runners = Enum.filter(Runners.list(), &(&1.id in runner_ids))

    case Enum.reject(runners, &(&1.state == "ended")) do
      [] -> runners
      unended -> await_change(runners, unended, runner_ids, until_ms)
    end
  end

  defp await_change(runners, unended, runner_ids, until_ms) do
    receive do
      {:ticket_event, %{type: "infrastructure.github_runner_changed"}} -> await_ended(runner_ids, until_ms)
    after
      max(until_ms - System.monotonic_time(:millisecond), 0) ->
        Logger.warning("GitHub runners whose job failed did not end, so whether their disks were full is not known runner_ids=#{Enum.map_join(unended, ",", & &1.id)}")
        runners
    end
  end
end
