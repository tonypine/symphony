defmodule SymphonyElixir.InternetAccessConfigTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.SystemSchema

  defp symphony(repo_fields) do
    %{
      "issues" => %{"provider" => "memory"},
      "execution" => %{"harnesses" => %{"claude" => %{"command" => "claude --dangerously-skip-permissions", "small_model" => %{"anthropic" => "small-test"}}}},
      "runs" => %{"default" => %{"harness" => "claude", "provider" => "anthropic", "model" => "claude-test"}},
      "repositories" => [Map.merge(%{"key" => "app", "workflow" => "WORKFLOW.md", "route" => %{"team" => "Test"}}, repo_fields)]
    }
  end

  defp repo(key, internet_access) do
    %{
      "name" => key,
      "path" => Path.dirname(Workflow.workflow_file_path()),
      "workflow" => Path.basename(Workflow.workflow_file_path()),
      "team" => "Test",
      "labels" => [key],
      "internet_access" => internet_access
    }
  end

  describe "parsing" do
    test "a repository that sets nothing is strict" do
      assert {:ok, system} = SystemSchema.parse(symphony(%{}))
      assert hd(system.repos).internet_access == "strict"
    end

    test "a repository's internet_access parses, and anything but strict or open is rejected" do
      assert {:ok, system} = SystemSchema.parse(symphony(%{"internet_access" => "open"}))
      assert hd(system.repos).internet_access == "open"

      assert {:error, {:invalid_symphony_config, message}} = SystemSchema.parse(symphony(%{"internet_access" => "wide"}))
      assert message =~ "internet_access"
    end

    test "the key is one an operator may set, so the macOS manifest has a control for it" do
      assert "repositories[].internet_access" in SystemSchema.operator_key_paths()
    end
  end

  describe "Config.internet_access/1" do
    test "is each repository's own, strict by default" do
      write_workflow_file!(Workflow.workflow_file_path(), repos: [repo("api", "open"), repo("web", nil)])

      assert Config.internet_access("api") == "open"
      assert Config.internet_access("web") == "strict"
    end

    test "is strict for a repository Symphony does not know" do
      write_workflow_file!(Workflow.workflow_file_path(), repos: [repo("api", "open")])

      assert Config.internet_access("nowhere") == "strict"
    end
  end
end
