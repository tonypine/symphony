defmodule Mix.Tasks.UiPlaces.Check do
  use Mix.Task

  alias Mix.Tasks.UiAdapters.Conformance
  alias SymphonyElixir.{GitConfigCommands, RepoManifest}
  alias SymphonyElixir.RemoteRuns.QaProducts
  alias SymphonyElixir.RepoManifest.{Places, Product}
  alias SymphonyElixir.UiDriver.Adapter

  @shortdoc "Opens every named place of an app and proves it, with no agent"

  @moduledoc """
  Opens the places a product of this repository's manifest declares (`ui.<platform>.places` in
  `.symphony/manifest.yml`), each from another one, with its params' examples and the data that holds
  them, and proves each on screen (`SymphonyElixir.UiDriver.PlaceCheck`): the check that a place the
  manifest names is one QA can be put on. It fails naming each place that did not open, or whose proof
  also shows elsewhere, and why.

      mix ui_places.check <adapter> --product <product> [--places home,ticket] [--base <commit>] [--built]

  `--places` checks those alone; `--base` those the change from that commit to HEAD reaches: a place it
  declares anew or otherwise, or whose screen is made of a file it touches (the place's `files` and
  `parts`). With `--list` nothing is opened: it prints `places=` and the JSON list of their names, a
  GitHub step output. The product is built and started as a QA pass does; `fixture` is the web
  conformance fixture, as for `mix ui_adapters.conformance`, whose `--adapters-directory` it takes too.
  `--built` says the build the product starts from (its `ui.target.build`) was made already from this
  tree, by a job that then holds a shared desktop for the check alone: it is started as it is.
  """

  @switches [
    product: :string,
    places: :string,
    base: :string,
    list: :boolean,
    built: :boolean,
    adapters_directory: :string
  ]

  @impl Mix.Task
  def run(args) do
    {opts, arguments} = OptionParser.parse!(args, strict: @switches)

    with [adapter] <- arguments,
         true <- Adapter.valid_name?(adapter),
         product when is_binary(product) <- opts[:product] do
      answer(adapter, product, names(adapter, product, opts), opts)
    else
      _wrong -> Mix.raise("usage: mix ui_places.check <adapter> --product <product> [--places <place>,...] [--base <commit>] [--list] [--built]")
    end
  end

  defp answer(adapter, product, names, opts) do
    cond do
      opts[:list] -> Mix.shell().info("places=" <> Jason.encode!(if(names == :all, do: ["all"], else: names)))
      names == [] -> Mix.shell().info("The change reaches no place of #{product}.")
      true -> check(adapter, names, opts)
    end
  end

  defp check(adapter, names, opts) do
    System.put_env(%{"UI_PLACES" => if(names == :all, do: "", else: Enum.join(names, ",")), "UI_BUILT" => to_string(opts[:built] == true)})
    Conformance.run_suite(adapter, Keyword.take(opts, [:product, :adapters_directory]), "ui_places_check")
  end

  defp names(adapter, product, opts) do
    case {opts[:places], opts[:base]} do
      {nil, nil} -> :all
      {nil, base} -> reached(adapter, product, base)
      {places, _base} -> String.split(places, ",", trim: true)
    end
  end

  defp reached(adapter, name, base) do
    manifest = read!("HEAD")

    case product(manifest, name, adapter) do
      nil ->
        Mix.raise("ui_places.check: #{name} is no product of .symphony/manifest.yml that #{adapter} drives")

      product ->
        Places.reached(manifest, product, base_places(base, name, adapter), changed_files(base))
    end
  end

  # Nil when the base's manifest cannot be read: every place is then a new one.
  defp base_places(base, name, adapter) do
    case RepoManifest.read(".", base) do
      {:ok, manifest} -> if product = product(manifest, name, adapter), do: Places.declared(product), else: %{}
      _unread -> nil
    end
  end

  defp read!(commit) do
    case RepoManifest.read(".", commit) do
      {:ok, manifest} -> manifest
      {:error, reason} -> Mix.raise("ui_places.check: the manifest at #{commit} could not be read: #{inspect(reason)}")
    end
  end

  defp product(manifest, name, adapter) do
    on_platforms =
      for %Product{name: ^name} = product <- manifest.products,
          {platform, _ui} <- product.ui_by_platform,
          do: Product.get_on_platform(product, platform)

    Enum.find(on_platforms, &(QaProducts.adapter_name(&1) == adapter))
  end

  defp changed_files(base) do
    case System.cmd("git", GitConfigCommands.subcommand_args(["diff", "--name-only", "--no-renames", base, "HEAD"]), stderr_to_stdout: true) do
      {output, 0} -> String.split(output, "\n", trim: true)
      {output, _status} -> Mix.raise("ui_places.check: what changed since #{base} could not be read: #{String.trim(output)}")
    end
  end
end
