defmodule SymphonyElixir.BrowserDownloadsConfigTest do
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

  defp repo(key, browser_downloads) do
    %{
      "name" => key,
      "path" => Path.dirname(Workflow.workflow_file_path()),
      "workflow" => Path.basename(Workflow.workflow_file_path()),
      "team" => "Test",
      "labels" => [key],
      "browser_downloads" => browser_downloads
    }
  end

  test "a repository's browser_downloads is on by default, parses off, and rejects anything else" do
    assert {:ok, system} = SystemSchema.parse(symphony(%{}))
    assert hd(system.repos).browser_downloads == "on"
    assert {:ok, system} = SystemSchema.parse(symphony(%{"browser_downloads" => "off"}))
    assert hd(system.repos).browser_downloads == "off"

    assert {:error, {:invalid_symphony_config, message}} = SystemSchema.parse(symphony(%{"browser_downloads" => "some"}))
    assert message =~ "browser_downloads"
    assert "repositories[].browser_downloads" in SystemSchema.operator_key_paths()
  end

  test "Config.browser_downloads?/1 is each repository's own, and false for one Symphony does not know" do
    write_workflow_file!(Workflow.workflow_file_path(), repos: [repo("api", "off"), repo("web", nil)])

    refute Config.browser_downloads?("api")
    assert Config.browser_downloads?("web")
    refute Config.browser_downloads?("nowhere")
  end
end
