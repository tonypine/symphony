defmodule SymphonyElixir.PlaybookSettingsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Config.{RepoWorkflowSchema, SystemSchema}
  alias SymphonyElixir.{PlaybookSettings, QaAgent.Selection}

  @base %{
    "issues" => %{"provider" => "memory"},
    "repositories" => [%{"key" => "web"}],
    "execution" => %{"harnesses" => %{"codex" => %{"command" => "codex app-server"}}},
    "runs" => %{"default" => %{"harness" => "codex", "provider" => "openai", "model" => "gpt-test"}}
  }

  defp macos_app(settings), do: %{"macos_app" => Map.merge(%{"build" => "make app", "app" => "build/App.app"}, settings)}

  describe "validate/1" do
    test "leaves unset and non-map playbooks to the caller" do
      assert PlaybookSettings.validate(%{macos_app: %{appearance: nil}, cli: nil, web: "on"}) == :ok
      assert PlaybookSettings.validate(nil) == :ok
    end

    test "fails symphony.yml and a repository's WORKFLOW.md with the key it names" do
      playbooks = macos_app(%{"appearance" => "sepia"})

      assert {:error, {:invalid_symphony_config, message}} = SystemSchema.parse(Map.put(@base, "auto_review", %{"playbooks" => playbooks}))
      assert message == "auto_review.playbooks.macos_app.appearance must be light or dark"

      assert {:error, {:invalid_repo_workflow_config, message}} = RepoWorkflowSchema.parse(%{"auto_review" => %{"playbooks" => playbooks}})
      assert message == "auto_review.playbooks.macos_app.appearance must be light or dark"

      good = macos_app(%{"appearance" => "light"})
      assert {:ok, _config} = SystemSchema.parse(Map.put(@base, "auto_review", %{"playbooks" => good}))
      assert {:ok, _workflow} = RepoWorkflowSchema.parse(%{"auto_review" => %{"playbooks" => good}})
    end
  end

  describe "the QA target" do
    test "defaults to dark at 2560×1440" do
      assert PlaybookSettings.default_window_size() == {2560, 1440}
      assert PlaybookSettings.default_appearance() == "dark"
      assert PlaybookSettings.window_size(%{}) == {2560, 1440}
      assert PlaybookSettings.appearance(%{}) == "dark"
      assert PlaybookSettings.appearance(%{"appearance" => nil}) == "dark"
      assert {PlaybookSettings.min_window_size(), PlaybookSettings.max_window_size()} == {320, 8192}
      assert PlaybookSettings.appearances() == ["light", "dark"]
    end

    test "takes a playbook's own values, with atom or string keys, and the default for one out of range" do
      assert PlaybookSettings.window_size(%{"window_width" => 1440, "window_height" => 900}) == {1440, 900}
      assert PlaybookSettings.window_size(%{window_width: 1366, window_height: 768}) == {1366, 768}
      assert PlaybookSettings.window_size(%{"window_width" => 100, "window_height" => "900"}) == {2560, 1440}
      assert PlaybookSettings.appearance(%{appearance: "light"}) == "light"
      assert PlaybookSettings.appearance(%{"appearance" => "sepia"}) == "dark"
    end

    test "accepts whole points in range and light or dark, and names the key that is wrong" do
      assert PlaybookSettings.validate(macos_app(%{"window_width" => 1440, "window_height" => 900, "appearance" => "light"})) == :ok
      assert PlaybookSettings.validate(macos_app(%{"window_width" => nil, "appearance" => nil})) == :ok

      for {settings, message} <- [
            {%{"window_width" => 319}, "auto_review.playbooks.macos_app.window_width must be a whole number of points from 320 to 8192"},
            {%{"window_height" => "768"}, "auto_review.playbooks.macos_app.window_height must be a whole number of points from 320 to 8192"},
            {%{"window_width" => 9000}, "auto_review.playbooks.macos_app.window_width must be a whole number of points from 320 to 8192"},
            {%{"appearance" => "Dark"}, "auto_review.playbooks.macos_app.appearance must be light or dark"}
          ] do
        assert PlaybookSettings.validate(macos_app(settings)) == {:error, message}
      end
    end

    test "the macos_app playbook carries it" do
      [macos_app] =
        %{playbooks: macos_app(%{"window_width" => 1440, "window_height" => 900, "appearance" => "light"})}
        |> Selection.playbooks()
        |> Enum.filter(&(&1.kind == "macos_app"))

      assert %{window_size: {1440, 900}, appearance: "light"} = macos_app
      refute Map.has_key?(macos_app, :wide_pass_size)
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
