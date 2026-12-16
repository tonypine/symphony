defmodule SymphonyElixir.PlaybookSettingsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Config.{RepoWorkflowSchema, SystemSchema}
  alias SymphonyElixir.PlaybookSettings

  @base %{
    "issues" => %{"provider" => "memory"},
    "repositories" => [%{"key" => "web"}],
    "execution" => %{"harnesses" => %{"codex" => %{"command" => "codex app-server"}}},
    "runs" => %{"default" => %{"harness" => "codex", "provider" => "openai", "model" => "gpt-test"}}
  }

  defp macos_app(settings), do: %{"macos_app" => Map.merge(%{"build" => "make app", "app" => "build/App.app"}, settings)}

  describe "validate/1" do
    test "leaves unset and non-map playbooks to the caller" do
      assert PlaybookSettings.validate(%{macos_app: %{build: "make app"}, cli: nil, web: "on"}) == :ok
      assert PlaybookSettings.validate(nil) == :ok
    end

    test "fails symphony.yml with the key it names" do
      playbooks = macos_app(%{"dev_server" => true})

      assert {:error, {:invalid_symphony_config, message}} = SystemSchema.parse(Map.put(@base, "auto_review", %{"playbooks" => playbooks}))
      assert message =~ "auto_review.playbooks.macos_app.dev_server is gone"
    end
  end

  describe "the server's old descriptions" do
    test "are refused, on any playbook, naming the repo manifest, where the server is described" do
      for {kind, key, value} <- [{"macos_app", "dev_server", true}, {"macos_app", "dev_server", false}, {"macos_app", "live", %{"start_cmd" => "start"}}, {"cli", "live", nil}] do
        playbooks = %{kind => Map.put(%{"build" => "make app", "app" => "build/App.app"}, key, value)}

        assert PlaybookSettings.validate(playbooks) ==
                 {:error, "auto_review.playbooks.#{kind}.#{key} is gone: the server a QA pass starts is a product of the repo manifest (app.needs)"}
      end
    end

    test "a repository's WORKFLOW.md that still has them loads without the server it ran beside the app" do
      playbooks = macos_app(%{"dev_server" => true})
      verification = %{"dev_server" => %{"start_cmd" => "bin/hub"}}
      assert {:ok, workflow} = RepoWorkflowSchema.parse(%{"verification" => verification, "auto_review" => %{"playbooks" => playbooks}})
      assert workflow.verification.dev_server.start_cmd == nil
      refute Map.has_key?(workflow.auto_review["playbooks"]["macos_app"], "dev_server")
    end

    test "a repository's WORKFLOW.md that still sets the server's `runs` rule loads without it and keeps the server" do
      verification = %{"enabled" => true, "dev_server" => %{"start_cmd" => "bin/hub", "health_check_url" => "http://x/", "runs" => "symphony_host"}}
      assert {:ok, workflow} = RepoWorkflowSchema.parse(%{"verification" => verification})
      assert workflow.verification.dev_server.start_cmd == "bin/hub"
      refute Map.has_key?(workflow.configured_paths["verification"]["dev_server"], "runs")
    end
  end
end
