defmodule SymphonyElixir.RepoManifest.DirectCalls do
  @moduledoc """
  The files the code of a `reach: direct_calls` part calls directly, read from the compiled code
  when a reach is traced, never listed in the map nor kept: a part whose code runs elsewhere with
  code it shares (Symphony's runner, built from the server's library) is reached by a change to
  what it calls, as by a change to its own files.

  `read_graph/2` runs `mix xref graph --format json` in the repository, the dependency graph of its
  compiled code: each source file with the files it depends on, by a compile, export or runtime
  edge. `called_by/2` keeps, for each such part, the edges whose source the part owns (its
  `paths`, `SymphonyElixir.RepoManifest.Ownership.matches?/2`): their sinks outside its own paths are
  what it calls directly; one step, never what those call in turn. The answer is deterministic for
  a tree, and a graph that cannot be read is an error, never an empty graph: the caller fails
  closed.
  """

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Ownership, Part}

  @typedoc "Each source file with the files it depends on directly, by the edge's label."
  @type graph :: %{String.t() => %{String.t() => String.t()}}

  @typedoc "How a command is run: `System.cmd/3`'s arguments and answer."
  @type runner :: (String.t(), [String.t()], keyword() -> {String.t(), non_neg_integer()})

  @doc "Whether any part of `manifest`'s map is reached by what its code calls directly."
  @spec any?(RepoManifest.t()) :: boolean()
  def any?(%RepoManifest{parts: parts}), do: Enum.any?(parts, &(&1.reach == :direct_calls))

  @doc """
  The direct dependency graph of the compiled code in `repo`, by `mix xref graph --format json`.
  `opts`: `:mix_env`, the build to read (the environment's own `MIX_ENV`, else Mix's default, by
  default), so a caller whose build is compiled reads it with no compile of another; `:run`, how the
  command runs (`System.cmd/3` by default). `{:error, reason}` when the command fails or its answer
  is not a graph.
  """
  @spec read_graph(Path.t(), keyword()) :: {:ok, graph()} | {:error, String.t()}
  def read_graph(repo, opts) do
    run = Keyword.get(opts, :run, &System.cmd/3)
    env = for mix_env <- List.wrap(opts[:mix_env]), do: {"MIX_ENV", to_string(mix_env)}
    output = Path.join(System.tmp_dir!(), "xref-graph-#{System.unique_integer([:positive])}.json")

    try do
      case run.("mix", ["xref", "graph", "--format", "json", "--output", output], cd: repo, env: env, stderr_to_stdout: true) do
        {_printed, 0} -> decode(File.read(output))
        {printed, status} -> {:error, "mix xref graph exited with #{status}: #{String.trim(printed)}"}
      end
    after
      File.rm(output)
    end
  end

  defp decode({:ok, json}) do
    case Jason.decode(json) do
      {:ok, %{} = graph} -> if Enum.all?(graph, &edges?/1), do: {:ok, graph}, else: {:error, "mix xref graph's answer is not a graph"}
      _not_json -> {:error, "mix xref graph's answer is not JSON"}
    end
  end

  defp decode({:error, reason}), do: {:error, "mix xref graph wrote no graph: #{:file.format_error(reason)}"}

  defp edges?({source, %{} = sinks}) when is_binary(source), do: Enum.all?(sinks, fn {sink, label} -> is_binary(sink) and is_binary(label) end)
  defp edges?(_entry), do: false

  @doc """
  For each file the code of a `reach: direct_calls` part of `manifest` calls directly (`graph`'s
  edges from a file the part owns to one it does not), the ids of those parts, in map order.
  """
  @spec called_by(RepoManifest.t(), graph()) :: %{String.t() => [String.t()]}
  def called_by(%RepoManifest{parts: parts}, graph) do
    for %Part{reach: :direct_calls} = part <- parts,
        {source, sinks} <- graph,
        owns?(part, source),
        sink <- Map.keys(sinks),
        not owns?(part, sink),
        reduce: %{} do
      called -> Map.update(called, sink, [part.id], &if(part.id in &1, do: &1, else: &1 ++ [part.id]))
    end
  end

  defp owns?(%Part{paths: paths}, file), do: Enum.any?(paths, &Ownership.matches?(&1, file))
end
