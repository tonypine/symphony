defmodule SymphonyElixir.UiDriver.Capabilities do
  @moduledoc """
  What one UI adapter can do: its `capabilities.json` (`priv/ui_driver/capabilities.schema.json`),
  which `hello` also returns.

  Every tool with a protocol method, and every variant (`ui_look.crop`, ...), is declared
  `supported`, `limited` (with the limit) or `unsupported` (with the reason), so a gap is known
  before it is tried. A core tool that is not `supported` makes the file invalid. A supported tool
  whose platform query is slower than the protocol expects declares `max_ms`, the longest one call
  takes, and why (`limit`): it is listed among the gaps, and the conformance cases hold the
  adapter to it. `ui_wait_for`,
  `ui_measure`, `ui_write_workspace_file` and `ui_keep_file` are built by Symphony from `find`/`read` frames
  and file reads and writes, so they are always supported and never declared.

  `requires` names the host capabilities the adapter needs, each with a version or `true`; an OS
  permission grant is one of them, named `<what>-grant` (`accessibility-grant`), so placement
  checks it and a host that lacks it answers `environment_fault` naming it.
  """

  alias SymphonyElixir.UiDriver.Protocol

  @schema_path Path.expand("../../../priv/ui_driver/capabilities.schema.json", __DIR__)
  @external_resource @schema_path
  @schema @schema_path |> File.read!() |> Jason.decode!()
  @key {__MODULE__, :resolved}
  @runner_tools ~w(ui_places ui_wait_for ui_measure ui_write_workspace_file ui_keep_file)

  @enforce_keys [:adapter, :protocol]
  defstruct [:adapter, :protocol, tools: %{}, bounds: %{}, requires: %{}]

  @type status :: :supported | {:limited, String.t()} | {:unsupported, String.t()}
  @type gap :: %{tool: String.t(), status: :limited | :unsupported, reason: String.t()}
  @type t :: %__MODULE__{
          adapter: String.t(),
          protocol: pos_integer(),
          tools: %{String.t() => status()},
          bounds: %{String.t() => %{max_ms: pos_integer(), limit: String.t()}},
          requires: %{String.t() => String.t() | true}
        }

  @doc "Reads and checks an adapter's `capabilities.json`."
  @spec load(Path.t()) :: {:ok, t()} | {:error, {:invalid, [String.t()]}}
  def load(path) do
    with {:read, {:ok, contents}} <- {:read, File.read(path)},
         {:decode, {:ok, document}} <- {:decode, Jason.decode(contents)} do
      parse(document)
    else
      {:read, {:error, reason}} -> {:error, {:invalid, ["#{path} cannot be read: #{:file.format_error(reason)}"]}}
      {:decode, {:error, error}} -> {:error, {:invalid, ["#{path} is not JSON: #{Exception.message(error)}"]}}
    end
  end

  @doc "Checks a capabilities document already decoded, such as the one `hello` returns."
  @spec parse(term()) :: {:ok, t()} | {:error, {:invalid, [String.t()]}}
  def parse(document) do
    with :ok <- validate(document),
         tools = Map.new(document["tools"], fn {tool, declaration} -> {tool, status_of(declaration)} end),
         :ok <- core_supported(tools) do
      {:ok,
       %__MODULE__{
         adapter: document["adapter"],
         protocol: document["protocol"],
         tools: tools,
         bounds: bounds_of(document["tools"]),
         requires: document["requires"]
       }}
    end
  end

  defp bounds_of(declarations) do
    for {tool, %{"max_ms" => max_ms, "limit" => limit}} <- declarations, into: %{}, do: {tool, %{max_ms: max_ms, limit: limit}}
  end

  defp status_of(%{"status" => "supported"}), do: :supported
  defp status_of(%{"status" => "limited", "limit" => limit}), do: {:limited, limit}
  defp status_of(%{"status" => "unsupported", "reason" => reason}), do: {:unsupported, reason}

  defp core_supported(tools) do
    case for tool <- core_tools(), tools[tool] != :supported, do: "#{tool} is a core tool and must be supported" do
      [] -> :ok
      problems -> {:error, {:invalid, problems}}
    end
  end

  @doc "A tool's status for this adapter. A tool Symphony builds is always supported."
  @spec status(t(), String.t()) :: status()
  def status(%__MODULE__{tools: tools}, tool) do
    cond do
      tool in @runner_tools -> :supported
      Map.has_key?(tools, tool) -> Map.fetch!(tools, tool)
      true -> {:unsupported, "#{tool} is not a QA tool"}
    end
  end

  @doc """
  The tools this adapter declares limited or unsupported, and the supported tools it declares
  slow (`max_ms`, listed as limited), sorted by tool.
  """
  @spec gaps(t()) :: [gap()]
  def gaps(%__MODULE__{tools: tools, bounds: bounds}) do
    declared = for {tool, {status, reason}} <- tools, do: %{tool: tool, status: status, reason: reason}
    slow = for {tool, %{max_ms: max_ms, limit: limit}} <- bounds, do: %{tool: tool, status: :limited, reason: "answers within #{max_ms} ms: #{limit}"}
    Enum.sort_by(declared ++ slow, & &1.tool)
  end

  @doc "The longest one call of a tool takes, when the adapter declares it slow; else nil."
  @spec max_ms(t(), String.t()) :: pos_integer() | nil
  def max_ms(%__MODULE__{bounds: bounds}, tool), do: get_in(bounds, [tool, :max_ms])

  @doc "The host capabilities the adapter needs, each with a version or `true`."
  @spec requires(t()) :: %{String.t() => String.t() | true}
  def requires(%__MODULE__{requires: requires}), do: requires

  @doc "Every tool an adapter declares: one per protocol method, then the variants."
  @spec declared_tools() :: [String.t()]
  def declared_tools, do: Enum.map(Protocol.methods(), &Protocol.tool/1) ++ Enum.sort(Map.keys(Protocol.variants()))

  @doc "The tools every adapter supports."
  @spec core_tools() :: [String.t()]
  def core_tools, do: for(method <- Protocol.methods(), Protocol.group(method) == "core", do: Protocol.tool(method))

  @doc "The tools Symphony builds itself, never declared."
  @spec runner_tools() :: [String.t()]
  def runner_tools, do: @runner_tools

  @doc "The declared tools of one group."
  @spec group_tools(String.t()) :: [String.t()]
  def group_tools(group) do
    methods = for method <- Protocol.methods(), Protocol.group(method) == group, do: Protocol.tool(method)
    variants = for {name, %{group: ^group}} <- Enum.sort(Protocol.variants()), do: name
    methods ++ variants
  end

  defp validate(document) do
    case ExJsonSchema.Validator.validate(resolved(), document) do
      :ok -> :ok
      {:error, errors} -> {:error, {:invalid, Enum.map(errors, fn {message, path} -> "#{path}: #{message}" end)}}
    end
  end

  defp resolved do
    case :persistent_term.get(@key, nil) do
      nil ->
        schema = ExJsonSchema.Schema.resolve(@schema)
        :persistent_term.put(@key, schema)
        schema

      schema ->
        schema
    end
  end
end
