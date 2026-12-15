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
    test "defaults to dark at 5120×2880 pixels, the whole QA screen" do
      assert PlaybookSettings.default_window_size() == {5120, 2880}
      assert PlaybookSettings.default_appearance() == "dark"
      assert PlaybookSettings.window_size(%{}) == {5120, 2880}
      assert PlaybookSettings.appearance(%{}) == "dark"
      assert PlaybookSettings.appearance(%{"appearance" => nil}) == "dark"
      assert {PlaybookSettings.min_window_size(), PlaybookSettings.max_window_size()} == {640, 16_384}
      assert PlaybookSettings.appearances() == ["light", "dark"]
    end

    test "takes a playbook's own values, with atom or string keys, and the default for one out of range" do
      assert PlaybookSettings.window_size(%{"window_width_pixels" => 2880, "window_height_pixels" => 1800}) == {2880, 1800}
      assert PlaybookSettings.window_size(%{window_width_pixels: 1366, window_height_pixels: 768}) == {1366, 768}
      assert PlaybookSettings.window_size(%{"window_width_pixels" => 100, "window_height_pixels" => "900"}) == {5120, 2880}
      assert PlaybookSettings.appearance(%{appearance: "light"}) == "light"
      assert PlaybookSettings.appearance(%{"appearance" => "sepia"}) == "dark"
    end

    test "accepts whole pixels in range and light or dark, and names the key that is wrong" do
      assert PlaybookSettings.validate(macos_app(%{"window_width_pixels" => 2880, "window_height_pixels" => 1800, "appearance" => "light"})) == :ok
      assert PlaybookSettings.validate(macos_app(%{"window_width_pixels" => nil, "appearance" => nil})) == :ok

      for {settings, message} <- [
            {%{"window_width_pixels" => 639}, "auto_review.playbooks.macos_app.window_width_pixels must be a whole number of pixels from 640 to 16384"},
            {%{"window_height_pixels" => "768"}, "auto_review.playbooks.macos_app.window_height_pixels must be a whole number of pixels from 640 to 16384"},
            {%{"window_width_pixels" => 17_000}, "auto_review.playbooks.macos_app.window_width_pixels must be a whole number of pixels from 640 to 16384"},
            {%{"appearance" => "Dark"}, "auto_review.playbooks.macos_app.appearance must be light or dark"}
          ] do
        assert PlaybookSettings.validate(macos_app(settings)) == {:error, message}
      end
    end

    test "the macos_app playbook carries it" do
      [macos_app] =
        %{playbooks: macos_app(%{"window_width_pixels" => 2880, "window_height_pixels" => 1800, "appearance" => "light"})}
        |> Selection.playbooks()
        |> Enum.filter(&(&1.kind == "macos_app"))

      assert %{window_size: {2880, 1800}, appearance: "light"} = macos_app
      refute Map.has_key?(macos_app, :wide_pass_size)
    end
  end

  describe "a size written in points, before sizes were in pixels" do
    test "is refused by a symphony.yml's check, naming the pixel key and the scale" do
      assert PlaybookSettings.validate(macos_app(%{"window_height" => 900})) ==
               {:error, "auto_review.playbooks.macos_app.window_height is gone: the size is in pixels now, window_height_pixels, 2 for each point"}
    end

    test "in a repository's WORKFLOW.md loads as the same real size, and a pixel key beside it wins" do
      playbooks = macos_app(%{"window_width" => 1440, "window_height" => 900, "window_height_pixels" => 2000})
      assert {:ok, workflow} = RepoWorkflowSchema.parse(%{"auto_review" => %{"playbooks" => Map.put(playbooks, "cli", nil)}})
      assert %{"window_width_pixels" => 2880, "window_height_pixels" => 2000} = macos_app = workflow.auto_review["playbooks"]["macos_app"]
      refute Map.has_key?(macos_app, "window_width")

      # One that is no size is refused as the pixel key's would be.
      assert {:error, {:invalid_repo_workflow_config, message}} = RepoWorkflowSchema.parse(%{"auto_review" => %{"playbooks" => macos_app(%{"window_width" => "wide"})}})
      assert message == "auto_review.playbooks.macos_app.window_width_pixels must be a whole number of pixels from 640 to 16384"
    end

    test "in a plan's stored window reads in pixels, and a window that is none reads as none" do
      assert PlaybookSettings.window_pixels(%{width: 1440, height: 900}) == %{width_pixels: 2880, height_pixels: 1800}
      assert PlaybookSettings.window_pixels(%{"width_pixels" => 2880, "height_pixels" => 1800}) == %{width_pixels: 2880, height_pixels: 1800}
      assert PlaybookSettings.window_pixels(%{width: 1440}) == nil
      assert PlaybookSettings.window_pixels(nil) == nil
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
