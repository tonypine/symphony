defmodule SymphonyElixir.DispatchConfigTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.{Schema, SystemSchema}

  @base %{
    "issues" => %{"provider" => "memory"},
    "repositories" => [%{"key" => "web"}],
    "execution" => %{"harnesses" => %{"codex" => %{"command" => "codex app-server"}}},
    "runs" => %{"default" => %{"harness" => "codex", "provider" => "openai", "model" => "gpt-test"}}
  }

  defp append_symphony_yml!(yaml) do
    path = Workflow.symphony_file_path()
    File.write!(path, File.read!(path) <> yaml)
    Cache.clear()
  end

  test "a window of 20 cycles when the section is missing" do
    write_workflow_file!(Workflow.workflow_file_path())

    assert %{shadow_window: 20} = Config.system!().dispatch

    assert {:ok, %{dispatch: %{shadow_window: 20}}} =
             SystemSchema.parse(Map.put(@base, "dispatch", %{"shadow_window" => nil}))
  end

  test "a symphony.yml that still sets dispatch.source loads, says once it does nothing, and drops it" do
    for value <- ["poll", "record", nil] do
      # The warnings are logged once per distinct config, so each case parses its own.
      config = Map.put(@base, "dispatch", %{"source" => value, "shadow_window" => 7})
      log = capture_log(fn -> send(self(), {:parsed, SystemSchema.parse(config)}) end)

      assert_received {:parsed, {:ok, system}}
      assert %Schema.Dispatch{shadow_window: 7} = system.dispatch
      refute Map.has_key?(Map.from_struct(system.dispatch), :source)
      assert log =~ "symphony.yml `dispatch.source` is deprecated and has no effect: the PR and CI pollers read Symphony's ticket records only"
      refute system |> SystemSchema.to_config_map() |> inspect() =~ "source: \"#{value}\""
    end
  end

  test "an operator file that sets dispatch.source loads, and the setting is no operator key" do
    write_workflow_file!(Workflow.workflow_file_path())
    append_symphony_yml!("dispatch:\n  source: record\n  shadow_window: 5\n")

    assert %{shadow_window: 5} = Config.system!().dispatch
    refute "dispatch.source" in SystemSchema.operator_key_paths()
    assert "dispatch.shadow_window" in SystemSchema.operator_key_paths()
  end

  test "refuses a window that isn't a positive whole number, naming the key" do
    for {value, error} <- [{0, "must be greater than 0"}, {-1, "must be greater than 0"}, {2.5, "is invalid"}, {"twenty", "is invalid"}] do
      assert {:error, {:invalid_symphony_config, message}} = SystemSchema.parse(Map.put(@base, "dispatch", %{"shadow_window" => value}))
      assert message == "dispatch.shadow_window #{error}"
    end
  end

  test "refuses an unknown key and a section that isn't an object" do
    assert {:error, {:invalid_symphony_config, "unknown symphony.yml key `dispatch.mode`"}} =
             SystemSchema.parse(Map.put(@base, "dispatch", %{"mode" => "poll"}))

    assert {:error, {:invalid_symphony_config, "`dispatch` must be an object"}} = SystemSchema.parse(Map.put(@base, "dispatch", 7))
  end

  test "still refuses the retired dispatch.max_concurrent with where its setting went" do
    assert {:error, {:invalid_symphony_config, "`dispatch.max_concurrent` is not valid; remove it; use `execution.concurrency.max_total`"}} =
             SystemSchema.parse(Map.put(@base, "dispatch", %{"max_concurrent" => 3, "source" => "poll"}))
  end
end
