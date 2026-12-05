defmodule SymphonyElixir.ProjectFiles do
  @moduledoc """
  The paths and command lines of a repository manifest's commands, for the tools that run them on
  some of a workspace's files: `SymphonyElixir.TestRunner` (tests) and
  `SymphonyElixir.StaticChecks` (formatters and static checks). A manifest entry runs in its `dir`
  (default the workspace's root), with the files under it, relative to it.
  """

  alias SymphonyElixir.RepoManifest.Command

  @doc """
  The directory a manifest entry runs in, relative to the workspace (`.` at the root), or why it
  has none: a `dir` with a placeholder this caller cannot fill (`{module_dir}`).
  """
  @spec command_dir(map()) :: {:ok, String.t()} | {:error, String.t()}
  def command_dir(entry) do
    dir = Map.get(entry, "dir", ".")

    with {:ok, _argv} <- expand(dir, %{}) do
      case dir |> String.trim_leading("./") |> String.trim_trailing("/") do
        "" -> {:ok, "."}
        dir -> {:ok, dir}
      end
    end
  end

  @doc "`template` expanded with `bindings` (`SymphonyElixir.RepoManifest.Command.expand/2`), or why it could not be, in words."
  @spec expand(String.t(), %{optional(atom()) => Command.binding()}) :: {:ok, [String.t()]} | {:error, String.t()}
  def expand(template, bindings) do
    case Command.expand(template, bindings) do
      {:ok, argv} -> {:ok, argv}
      {:error, {:unbound, name}} -> {:error, "could not expand the command: {#{name}} has no value here"}
      {:error, {:unsupported_placeholder, text}} -> {:error, "could not expand the command: #{text} is not a placeholder Symphony knows"}
    end
  end

  @doc "The `files` (relative to the workspace) under the directory `dir`, relative to it."
  @spec under_dir([String.t()], String.t()) :: [String.t()]
  def under_dir(files, "."), do: files
  def under_dir(files, dir), do: for(file <- files, String.starts_with?(file, dir <> "/"), do: Path.relative_to(file, dir))

  @doc "The shell line of the command `argv`: each argument quoted when the shell would read it otherwise."
  @spec command_line([String.t()]) :: String.t()
  def command_line(argv), do: Enum.map_join(argv, " ", &shell_quote/1)

  defp shell_quote(argument) do
    if Regex.match?(~r/^[\w@%+=:,.\/-]+$/, argument),
      do: argument,
      else: "'" <> String.replace(argument, "'", "'\\''") <> "'"
  end
end
