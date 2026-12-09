defmodule SymphonyElixir.BuildInfo do
  @moduledoc """
  The build of Symphony that is running: its version, the commit it was built from and the
  repository that commit lives in, the runner tree its remote runs run (`runner_tree/0`), whose
  tarball a host fetches from Symphony (`SymphonyElixir.Infrastructure.RunnerTarball`), and the
  run image a Linux host runs them in (`run_image/0`), base tools only, keyed by its own folder's
  tree (`run_image_tree/0`).

  The release workflow sets `SYMPHONY_BUILD_SHA`, `SYMPHONY_BUILD_REPO` and
  `SYMPHONY_BUILD_NUMBER` when it builds the binary, and `mix.exs` records them in the
  application environment under `:build`, with the runner tree: `SYMPHONY_RUNNER_TREE`, or the
  tree of `SYMPHONY_BUILD_SHA`; the run image's tree, `images/run`'s at that commit; and the tree
  of each UI adapter's folder at that commit (`adapter_tree/1`). A build from a checkout has no sha
  or repository, and its trees are the checkout's.
  """

  alias SymphonyElixir.RemoteRuns.RunnerRelease
  alias SymphonyElixir.UiDriver.Registry

  @run_image_repository "ghcr.io/tonypine/symphony-run"
  @run_image_folder "images/run"
  @adapter_artifact_repository "ghcr.io/tonypine/symphony-ui-adapter-"

  @type t :: %{version: String.t(), sha: String.t() | nil, repo: String.t() | nil}

  @doc """
  The running build. `version` matches the menu bar app's, for example `0.0.1.168`; `sha` is the
  full commit sha, nil when it is missing or not a hex sha.
  """
  @spec current() :: t()
  def current do
    build = Application.get_env(:symphony_elixir, :build, [])
    vsn = :symphony_elixir |> Application.spec(:vsn) |> to_string()

    %{
      version: version(vsn, present(build[:number])),
      sha: sha(build[:sha]),
      repo: present(build[:repo])
    }
  end

  @doc """
  The version the release workflow gives its run `number`, as the menu bar app reads it: the running
  build's base version (`mix.exs`) and the run number, for example `0.0.1.750`.
  """
  @spec release_version(pos_integer()) :: String.t()
  def release_version(number) when is_integer(number) and number > 0 do
    :symphony_elixir |> Application.spec(:vsn) |> to_string() |> version(Integer.to_string(number))
  end

  @doc """
  The runner tree of this build: the git tree hash of the source its runner release is built from,
  which the tarballs Symphony serves hosts are named by (`scripts/build-runner.sh`). A released
  build has the tree it recorded; a build from a checkout reads its `HEAD`'s
  (`RunnerRelease.current_tree/0`), nil when it is no git checkout.
  """
  @spec runner_tree() :: String.t() | nil
  def runner_tree do
    case tree(Application.get_env(:symphony_elixir, :build, [])[:runner_tree]) do
      nil -> RunnerRelease.current_tree()
      recorded -> recorded
    end
  end

  @doc """
  The tree of this build's run image: the git tree hash of its folder, `images/run`, which the
  release workflow publishes the image under, so it changes only when the image's own inputs do. A
  released build has the tree it recorded (`:run_image_tree`); a build from a checkout reads its
  `HEAD`'s (`RunnerRelease.folder_tree/2`), nil when it is no git checkout.
  """
  @spec run_image_tree() :: String.t() | nil
  def run_image_tree do
    case tree(Application.get_env(:symphony_elixir, :build, [])[:run_image_tree]) do
      nil -> RunnerRelease.folder_tree(@run_image_folder)
      recorded -> recorded
    end
  end

  @doc """
  The run image of this build, `ghcr.io/tonypine/symphony-run:<run_image_tree/0>`: the container a
  Linux host runs a run in, base tools only (the runner comes from Symphony); nil with no tree.
  """
  @spec run_image() :: String.t() | nil
  def run_image do
    if tree = run_image_tree(), do: @run_image_repository <> ":" <> tree
  end

  @doc """
  The run image's repository, a private package: a host pulls its images with the image pull
  credential Symphony hands over (`SymphonyElixir.Infrastructure.image_pull_credential/2`).
  """
  @spec run_image_repository() :: String.t()
  def run_image_repository, do: @run_image_repository

  @doc """
  The tree of UI adapter `name` in this build: the git tree hash of its folder, `adapters/<name>`,
  which the release workflow publishes its artifact under (`scripts/build-adapter.sh`). A released
  build has the trees it recorded (`:adapter_trees`); a build from a checkout reads its `HEAD`'s
  (`RunnerRelease.folder_tree/2`). Nil for an adapter the registry does not know
  (`SymphonyElixir.UiDriver.Registry`) and for a folder that is not committed.
  """
  @spec adapter_tree(String.t()) :: String.t() | nil
  def adapter_tree(name) when is_binary(name) do
    recorded = Application.get_env(:symphony_elixir, :build, [])[:adapter_trees] || %{}

    with {:ok, _entry} <- Registry.adapter(name),
         nil <- tree(recorded[name]) do
      RunnerRelease.folder_tree("adapters/" <> name)
    else
      {:error, :unknown_adapter} -> nil
      recorded_tree -> recorded_tree
    end
  end

  @doc """
  The artifact of UI adapter `name` in this build, `ghcr.io/tonypine/symphony-ui-adapter-<name>:<tree>`,
  the image a host fetches the adapter's folder from; nil when the adapter has no tree
  (`adapter_tree/1`).
  """
  @spec adapter_artifact(String.t()) :: String.t() | nil
  def adapter_artifact(name) when is_binary(name) do
    if tree = adapter_tree(name), do: @adapter_artifact_repository <> name <> ":" <> tree
  end

  @doc "The first seven characters of a commit sha, as Git abbreviates it."
  @spec short_sha(String.t()) :: String.t()
  def short_sha(sha) when is_binary(sha), do: String.slice(sha, 0, 7)

  defp version(vsn, nil), do: vsn
  defp version(vsn, number), do: "#{vsn}.#{number}"

  defp sha(value) do
    case present(value) do
      sha when is_binary(sha) -> if sha =~ ~r/\A[0-9a-f]{7,40}\z/i, do: String.downcase(sha)
      nil -> nil
    end
  end

  defp tree(value) do
    case present(value) do
      tree when is_binary(tree) -> if tree =~ ~r/\A[0-9a-f]{40}\z/i, do: String.downcase(tree)
      nil -> nil
    end
  end

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_value), do: nil
end
