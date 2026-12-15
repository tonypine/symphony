defmodule SymphonyElixir.ReviewAgent.MapSliceTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ReviewAgent.MapSlice

  # The review's source as `Context.build/5` gives it: the files at the reviewed head, and the changed paths.
  defp source(manifest, changed_paths) do
    head_file = fn
      ".symphony/manifest.yml" when is_binary(manifest) -> {:ok, manifest}
      _path -> {:error, :not_found}
    end

    %{head_file: head_file, changed_paths: changed_paths}
  end

  test "a runner change gives Code Review every connection it touches, both ways, with the scenarios covering each" do
    section = MapSlice.prompt_section(source(File.read!(".symphony/manifest.yml"), ["lib/symphony_elixir/runner/qa_steps.ex"]))

    assert section =~ "Confirm that the trace checked every connection in it on both sides"
    for id <- ~w(host-agent>runner runner>remote-runs runner>ui-adapters runner>model-apis mac-host-e2e), do: assert(section =~ ~s("#{id}"))
    assert section =~ ~s("delivery": "release")
    refute section =~ ~s("unknown")
  end

  test "a change the map gives no part, a head with no map or one Symphony cannot read, and a source with no reader give nothing" do
    manifest = File.read!(".symphony/manifest.yml")
    assert MapSlice.prompt_section(source(manifest, ["docs/notes.md"])) == ""
    assert MapSlice.prompt_section(source(nil, ["lib/symphony_elixir/runner.ex"])) == ""
    assert MapSlice.prompt_section(source("version: [", ["lib/symphony_elixir/runner.ex"])) == ""
    assert MapSlice.prompt_section(%{diff: ""}) == ""
  end
end
