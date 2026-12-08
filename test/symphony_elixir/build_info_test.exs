defmodule SymphonyElixir.BuildInfoTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.BuildInfo
  alias SymphonyElixir.RemoteRuns.RunnerRelease

  @tree "0123456789ABCDEF0123456789ABCDEF01234567"

  setup do
    previous = Application.fetch_env(:symphony_elixir, :build)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:symphony_elixir, :build, value)
        :error -> Application.delete_env(:symphony_elixir, :build)
      end
    end)
  end

  test "a released build reports its version with the build number, its commit and its repository" do
    Application.put_env(:symphony_elixir, :build,
      sha: " D3D301B0123456789ABCDEF0123456789ABCDEF0 ",
      repo: "https://github.com/acme/symphony",
      number: "168"
    )

    assert BuildInfo.current() == %{
             version: "0.0.1.168",
             sha: "d3d301b0123456789abcdef0123456789abcdef0",
             repo: "https://github.com/acme/symphony"
           }
  end

  test "a build from a checkout has no build number, commit or repository" do
    Application.put_env(:symphony_elixir, :build, sha: nil, repo: " ", number: "")
    assert BuildInfo.current() == %{version: "0.0.1", sha: nil, repo: nil}

    Application.delete_env(:symphony_elixir, :build)
    assert BuildInfo.current() == %{version: "0.0.1", sha: nil, repo: nil}
  end

  test "a sha that isn't hex is ignored" do
    Application.put_env(:symphony_elixir, :build, sha: "main", repo: "https://github.com/acme/symphony", number: nil)
    assert %{sha: nil} = BuildInfo.current()
  end

  test "short_sha abbreviates like Git" do
    assert BuildInfo.short_sha("d3d301b0123456789abcdef") == "d3d301b"
  end

  test "a released build runs remote runs with the runner tree it recorded, in the run image it recorded" do
    image_tree = String.duplicate("a", 40)

    Application.put_env(:symphony_elixir, :build,
      sha: nil,
      repo: nil,
      number: "168",
      runner_tree: " #{@tree} ",
      run_image_tree: image_tree
    )

    assert BuildInfo.runner_tree() == String.downcase(@tree)
    assert BuildInfo.run_image_tree() == image_tree
    assert BuildInfo.run_image() == "ghcr.io/tonypine/symphony-run:" <> image_tree
  end

  test "a build from a checkout runs the tree of the checkout's HEAD, in the image of HEAD's images/run" do
    for build <- [[runner_tree: nil, run_image_tree: nil], [runner_tree: "main", run_image_tree: "main"], []] do
      Application.put_env(:symphony_elixir, :build, build)
      assert BuildInfo.runner_tree() == RunnerRelease.current_tree()
      assert BuildInfo.run_image_tree() == RunnerRelease.folder_tree("images/run")
      assert BuildInfo.run_image() == "ghcr.io/tonypine/symphony-run:" <> RunnerRelease.folder_tree("images/run")
    end
  end

  test "the run image's tree is its own folder's, not the runner's" do
    Application.put_env(:symphony_elixir, :build, [])
    refute BuildInfo.run_image_tree() == BuildInfo.runner_tree()
  end

  test "a released build runs the adapter trees it recorded, each from its artifact" do
    Application.put_env(:symphony_elixir, :build, adapter_trees: %{"web-playwright" => " #{@tree} "})

    assert BuildInfo.adapter_tree("web-playwright") == String.downcase(@tree)
    assert BuildInfo.adapter_artifact("web-playwright") == "ghcr.io/tonypine/symphony-ui-adapter-web-playwright:" <> String.downcase(@tree)
  end

  test "a build from a checkout runs the tree of the adapter's folder in HEAD; an unknown adapter has none" do
    for build <- [[adapter_trees: %{}], [adapter_trees: %{"web-playwright" => "main"}], []] do
      Application.put_env(:symphony_elixir, :build, build)
      assert BuildInfo.adapter_tree("web-playwright") == RunnerRelease.folder_tree("adapters/web-playwright")
    end

    Application.put_env(:symphony_elixir, :build, adapter_trees: %{"web-selenium" => @tree})
    assert BuildInfo.adapter_tree("web-selenium") == nil
    assert BuildInfo.adapter_artifact("web-selenium") == nil
  end
end
