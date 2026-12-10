defmodule SymphonyElixir.UiDriver.Registry do
  @moduledoc """
  The UI adapters Symphony knows: `adapters/registry.yml`, one line per adapter, embedded when
  Symphony is built. The key is the adapter's name (`SymphonyElixir.UiDriver.Adapter`); each entry names the
  `platforms` it drives, the platforms it is the default for (`default_for`), the `runtime` that runs
  it and its `entry` program.

      web-playwright: {platforms: [web], default_for: [web], runtime: node, entry: bin/adapter.mjs}
  """

  alias SymphonyElixir.UiDriver.Adapter

  @registry_path Path.expand("../../../adapters/registry.yml", __DIR__)
  @external_resource @registry_path
  @registry_yaml File.read!(@registry_path)
  @key {__MODULE__, :entries}

  @type entry :: %{
          name: String.t(),
          platforms: [String.t()],
          default_for: [String.t()],
          runtime: String.t(),
          entry: String.t()
        }

  @doc "Reads a registry document; raises on an entry that is not one, and on a platform with two defaults."
  @spec parse!(String.t()) :: %{String.t() => entry()}
  def parse!(yaml) do
    entries = yaml |> YamlElixir.read_from_string!() |> Map.new(fn {name, entry} -> {name, entry!(name, entry)} end)

    defaults = entries |> Map.values() |> Enum.flat_map(& &1.default_for)

    case defaults -- Enum.uniq(defaults) do
      [] -> entries
      [platform | _more] -> raise ArgumentError, "more than one adapter is the default for #{platform}"
    end
  end

  defp entry!(name, %{"platforms" => [_ | _] = platforms, "runtime" => runtime, "entry" => entry} = fields)
       when is_binary(runtime) and is_binary(entry) do
    default_for = Map.get(fields, "default_for", [])

    unless Adapter.valid_name?(name), do: raise(ArgumentError, "#{inspect(name)} is not an adapter name: <platform>-<tool>")
    unless Adapter.platform(name) in platforms, do: raise(ArgumentError, "#{name} does not drive its own platform #{Adapter.platform(name)}")
    unless default_for -- platforms == [], do: raise(ArgumentError, "#{name} is a default for a platform it does not drive")

    %{name: name, platforms: platforms, default_for: default_for, runtime: runtime, entry: entry}
  end

  defp entry!(name, _fields), do: raise(ArgumentError, "#{inspect(name)} needs platforms, a runtime and an entry")

  @doc "Every adapter, by name: the registry Symphony was built with."
  @spec entries() :: %{String.t() => entry()}
  def entries do
    case :persistent_term.get(@key, nil) do
      nil ->
        entries = parse!(@registry_yaml)
        :persistent_term.put(@key, entries)
        entries

      entries ->
        entries
    end
  end

  @doc "The adapter named `name`."
  @spec adapter(String.t()) :: {:ok, entry()} | {:error, :unknown_adapter}
  def adapter(name), do: adapter(entries(), name)

  @doc "The adapter named `name` among `entries`."
  @spec adapter(%{String.t() => entry()}, String.t()) :: {:ok, entry()} | {:error, :unknown_adapter}
  def adapter(entries, name) do
    case Map.fetch(entries, name) do
      {:ok, entry} -> {:ok, entry}
      :error -> {:error, :unknown_adapter}
    end
  end

  @doc "The adapter a product of `platform` gets when its manifest names none."
  @spec default_for(String.t()) :: {:ok, entry()} | {:error, :unknown_adapter}
  def default_for(platform), do: default_for(entries(), platform)

  @doc "The adapter that is the default for `platform` among `entries`."
  @spec default_for(%{String.t() => entry()}, String.t()) :: {:ok, entry()} | {:error, :unknown_adapter}
  def default_for(entries, platform) do
    case entries |> Map.values() |> Enum.find(&(platform in &1.default_for)) do
      nil -> {:error, :unknown_adapter}
      entry -> {:ok, entry}
    end
  end
end
