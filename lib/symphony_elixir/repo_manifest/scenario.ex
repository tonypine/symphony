defmodule SymphonyElixir.RepoManifest.Scenario do
  @moduledoc """
  One end-to-end scenario of a repo manifest (`scenarios[]`, format v7): the parts and the
  connections (`from>to`) it covers, and how it runs. One with `run` is run whole by the End-to-end
  tests step when a change reaches a part it covers (`SymphonyElixir.StepList.e2e_scenarios/2`),
  from `dir` (the root when left out), with `tool`; which of its tests run is the tool's own
  business, never the manifest's. One with only a `workflow` runs in CI alone, where the workflow
  skips it when the change reaches none of what it covers (`mix manifest.reached_scenarios`). When it
  runs, on pull requests or only at a release, is the workflow's `on:` to say, never the manifest's.

  `needs`: `:desktop` runs it as a desktop job of the macOS host, `:emulator` on an Android
  emulator. `test_files`: its own files, globs from the repository's root, which only the scenario
  reads: no toolchain entry counts them among the files under its `dir`
  (`SymphonyElixir.StepList.Inputs`), and they are owned by the scenario.
  """

  @enforce_keys [:id, :covers]
  defstruct id: nil, covers: [], run: nil, dir: ".", tool: nil, workflow: nil, needs: [], test_files: []

  @type t :: %__MODULE__{
          id: String.t(),
          covers: [String.t()],
          run: String.t() | nil,
          dir: String.t(),
          tool: String.t() | nil,
          workflow: String.t() | nil,
          needs: [:desktop | :emulator],
          test_files: [String.t()]
        }

  @needs %{"desktop" => :desktop, "emulator" => :emulator}

  @doc "The scenario a validated `scenarios[]` entry declares."
  @spec from_document(map()) :: t()
  def from_document(%{"id" => id, "covers" => covers} = document) do
    %__MODULE__{
      id: id,
      covers: covers,
      run: document["run"],
      dir: document["dir"] || ".",
      tool: document["tool"],
      workflow: document["workflow"],
      needs: Enum.map(document["needs"] || [], &Map.fetch!(@needs, &1)),
      test_files: document["test_files"] || []
    }
  end
end
