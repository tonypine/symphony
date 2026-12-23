defmodule SymphonyElixir.Runner.BuildStore do
  @moduledoc """
  Runs a manifest's builds through `symphony-build`, the host's build store (`host_agent/internal/buildstore`), so a build
  asked for again on the same sources, platform and tools is put back instead of made: in a later step, QA pass or run of
  the ticket.

  A step is a build once it names what it leaves: an `app.builds` entry's `artifact`, an `app.prepare` step's `artifacts`.
  Any other step runs each time. `inputs` narrows the sources to those paths, `input_env` names the variables its result
  depends on (the step's own `env` is always one of them), and `keep` names the compiler's own folders.

  The host agent puts the command in every sandbox. A sandbox made by an agent from before it has none, and the step then
  runs as it is written.
  """

  @program "symphony-build"

  @doc """
  `step` (a manifest step: `run`, optional `dir` and `env`) as it is run: through the store when it names what it leaves
  and the sandbox has `program` (by default the one on the PATH). Its paths are the repository's, so it runs at the
  repository's root and enters its own `dir` there.
  """
  @spec stored(map(), String.t() | nil) :: map()
  def stored(step, program \\ System.find_executable(@program)) do
    case {artifacts(step), program} do
      {[_artifact | _more] = artifacts, program} when is_binary(program) ->
        words =
          [program] ++
            options("--artifact", artifacts) ++
            options("--input", step["inputs"]) ++
            options("--env", Enum.uniq(Map.keys(step["env"] || %{}) ++ (step["input_env"] || []))) ++
            options("--keep", step["keep"]) ++ ["--", "sh", "-c", in_directory(step)]

        step |> Map.delete("dir") |> Map.put("run", Enum.map_join(words, " ", &shell_quote/1))

      _runs_each_time ->
        step
    end
  end

  @doc "Whether this sandbox has the store's program."
  @spec available?() :: boolean()
  def available?, do: System.find_executable(@program) != nil

  @doc "Whether `step` names what it leaves, so the store keeps it."
  @spec build?(map()) :: boolean()
  def build?(step), do: artifacts(step) != []

  defp artifacts(%{"artifacts" => artifacts}) when is_list(artifacts), do: artifacts
  defp artifacts(%{"artifact" => artifact}) when is_binary(artifact), do: [artifact]
  defp artifacts(_step), do: []

  defp options(name, values), do: Enum.flat_map(values || [], &[name, &1])

  defp in_directory(%{"dir" => dir, "run" => run}) when is_binary(dir), do: "cd #{shell_quote(dir)} && { #{run}\n}"
  defp in_directory(%{"run" => run}), do: run

  defp shell_quote(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"
end
