defmodule SymphonyElixir.RepoManifest do
  @moduledoc """
  A repository's `.symphony/manifest.yml` (format v5): what Symphony runs a change
  to the repository with.

  `read/2` takes the file from a git commit, `parse/1` takes YAML text. Both validate
  against `priv/manifest.schema.json` and return the manifest or the list of problems.
  The manifest carries commands only; the step list is Symphony's.

  The v5 schema holds one `toolchain` object per repository; `toolchains` is a list so
  callers need not change when a repository gains more than one. A toolchain's `host`
  is its default host class; a single check can narrow it with `hosts`.
  """

  alias SymphonyElixir.GitConfigCommands
  alias SymphonyElixir.RepoManifest.Schema

  @manifest_path ".symphony/manifest.yml"

  defmodule Toolchain do
    @moduledoc "The `toolchain` of a repo manifest: how a workspace is set up and how a change is checked."

    @enforce_keys [:host]
    defstruct host: :linux,
              requires: [],
              runtimes: %{},
              install: [],
              prepare: [],
              secrets: [],
              network: [],
              env: %{},
              ignore: [],
              format: [],
              lint: [],
              types: [],
              generated: [],
              tests: [],
              wider: [],
              raw: %{}

    @type t :: %__MODULE__{
            host: :linux | :macos,
            requires: [String.t()],
            runtimes: %{optional(String.t()) => String.t()},
            install: [map],
            prepare: [map],
            secrets: [String.t()],
            network: [String.t()],
            env: %{optional(String.t()) => String.t()},
            ignore: [String.t()],
            format: [map],
            lint: [map],
            types: [map],
            generated: [map],
            tests: [map],
            wider: [map],
            raw: map
          }
  end

  @enforce_keys [:version]
  defstruct version: 5, toolchains: [], raw: %{}

  @type t :: %__MODULE__{version: 5, toolchains: [Toolchain.t()], raw: map}

  @toolchain_keys ~w(requires runtimes install prepare secrets network env ignore format lint types generated tests wider)
  # The fields' atoms, made here: `String.to_existing_atom/1` at parse time fails when nothing has
  # loaded `Toolchain` yet, as in a test run that reads a manifest first.
  @toolchain_fields Map.new(@toolchain_keys, &{&1, String.to_atom(&1)})

  @spec read(Path.t(), String.t()) ::
          {:ok, t} | {:error, :no_manifest | {:invalid, [String.t()]} | {:git, String.t()}}
  def read(clone_path, commit) do
    with {:ok, _sha} <- git(clone_path, ["rev-parse", "--verify", "--quiet", "#{commit}^{commit}"]),
         :ok <- manifest_presence(clone_path, commit),
         {:ok, yaml} <- git(clone_path, ["show", "#{commit}:#{@manifest_path}"]) do
      parse(yaml)
    end
  end

  # The commit resolved, so a path missing there is a repository without a manifest.
  defp manifest_presence(clone_path, commit) do
    case git(clone_path, ["cat-file", "-e", "#{commit}:#{@manifest_path}"]) do
      {:ok, _output} -> :ok
      {:error, {:git, _output}} -> {:error, :no_manifest}
    end
  end

  defp git(clone_path, args) do
    case System.cmd("git", ["-C", clone_path | GitConfigCommands.subcommand_args(args)], stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      {output, _status} -> {:error, {:git, String.trim(output)}}
    end
  rescue
    error in ErlangError -> {:error, {:git, Exception.message(error)}}
  end

  @spec parse(String.t()) :: {:ok, t} | {:error, {:invalid, [String.t()]}}
  def parse(yaml) when is_binary(yaml) do
    with {:ok, document} <- decode(yaml),
         :ok <- validate(document) do
      {:ok, build(document)}
    end
  end

  @doc "The manifest a decoded document holds (a run spec's `manifest`), validated as `parse/1` validates YAML."
  @spec from_document(map()) :: {:ok, t} | {:error, {:invalid, [String.t()]}}
  def from_document(document) when is_map(document) do
    with :ok <- validate(document), do: {:ok, build(document)}
  end

  @doc """
  Every secret name a manifest document (a run spec's `manifest`) lists, in any `secrets` list at
  any depth: its toolchains' and their checks'. Anything that is not a document lists none.
  """
  @spec secret_names(term()) :: [String.t()]
  def secret_names(%{} = document), do: Enum.flat_map(document, fn {key, value} -> secret_names(key, value) end)
  def secret_names(list) when is_list(list), do: Enum.flat_map(list, &secret_names/1)
  def secret_names(_value), do: []

  defp secret_names("secrets", names) when is_list(names), do: Enum.filter(names, &is_binary/1)
  defp secret_names(_key, value), do: secret_names(value)

  @doc "The host class a run for this manifest needs: macos when any toolchain, or any check in one, targets macos."
  @spec host_kind(t) :: :linux | :macos
  def host_kind(%__MODULE__{toolchains: toolchains}) do
    if Enum.any?(toolchains, &macos?/1), do: :macos, else: :linux
  end

  defp macos?(%Toolchain{host: :macos}), do: true

  defp macos?(%Toolchain{raw: raw}) do
    raw
    |> Map.take(~w(format lint types generated tests wider))
    |> Map.values()
    |> List.flatten()
    |> Enum.any?(fn check -> is_map(check) and "macos" in List.wrap(check["hosts"]) end)
  end

  defp decode(yaml) do
    case YamlElixir.read_from_string(yaml) do
      {:ok, document} -> {:ok, document}
      {:error, error} -> {:error, {:invalid, ["yaml: " <> Exception.message(error)]}}
    end
  end

  defp validate(document) do
    case Schema.validate(document) do
      :ok -> :ok
      {:error, problems} -> {:error, {:invalid, problems}}
    end
  end

  defp build(%{"version" => version} = document) do
    toolchains =
      case document["toolchain"] do
        %{} = toolchain -> [build_toolchain(toolchain)]
        nil -> []
      end

    %__MODULE__{version: version, toolchains: toolchains, raw: document}
  end

  defp build_toolchain(raw) do
    fields = for {key, field} <- @toolchain_fields, Map.has_key?(raw, key), do: {field, raw[key]}
    struct!(Toolchain, [host: host(raw["host"]), raw: raw] ++ fields)
  end

  defp host("macos"), do: :macos
  defp host(_linux_or_missing), do: :linux
end
