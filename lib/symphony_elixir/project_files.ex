defmodule SymphonyElixir.ProjectFiles do
  @moduledoc """
  Finds the project a file of a workspace belongs to, for the tools that run a project's own
  commands on some of its files: `SymphonyElixir.TestRunner` (tests) and
  `SymphonyElixir.StaticChecks` (formatters and static checks).

  A repository may hold several projects (Symphony: Elixir at the root, a Swift package in
  `macos/`). A file's project is the nearest directory at or above it, up to the workspace, that one
  of the given adapters knows by its marker (`project?/1`: it holds `mix.exs`, `Package.swift`, …).
  """

  @doc """
  The project of `file` (relative to `workspace`): its directory relative to the workspace (`.` at
  the root) and the `adapters` that know it, in their order; nil when no directory up to the
  workspace is a project of one of them.
  """
  @spec nearest(String.t(), Path.t(), [module()]) :: {String.t(), [module(), ...]} | nil
  def nearest(file, workspace, adapters) do
    file
    |> Path.dirname()
    |> Stream.iterate(&Path.dirname/1)
    |> Enum.reduce_while(nil, fn dir, nil ->
      case Enum.filter(adapters, & &1.project?(Path.join(workspace, dir))) do
        [] when dir == "." -> {:halt, nil}
        [] -> {:cont, nil}
        known -> {:halt, {dir, known}}
      end
    end)
  end

  @doc "`file` (relative to the workspace) relative to its project directory `dir`."
  @spec relative(String.t(), String.t()) :: String.t()
  def relative(file, "."), do: file
  def relative(file, dir), do: Path.relative_to(file, dir)

  @doc "The shell line of the command `argv`: each argument quoted when the shell would read it otherwise."
  @spec command_line([String.t()]) :: String.t()
  def command_line(argv), do: Enum.map_join(argv, " ", &shell_quote/1)

  defp shell_quote(argument) do
    if Regex.match?(~r/^[\w@%+=:,.\/-]+$/, argument),
      do: argument,
      else: "'" <> String.replace(argument, "'", "'\\''") <> "'"
  end
end
