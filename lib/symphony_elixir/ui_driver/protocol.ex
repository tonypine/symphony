defmodule SymphonyElixir.UiDriver.Protocol do
  @moduledoc """
  The UI driver protocol: what the QA tools and a UI adapter say to each other
  (`priv/ui_driver/protocol.schema.json`, read at compile time).

  JSON-RPC 2.0, one object per line over a byte stream (the adapter process's stdin and stdout,
  relayed by the host agent). A request Symphony stops waiting for is cancelled with a notification
  (`encode_cancel/1`). The first call is `hello {protocol}`; an adapter answering with a
  protocol outside `oldest_version/0` to `version/0` is refused. Each method is the adapter side
  of one `ui_*` tool and belongs to a group: `core`, which every adapter supports, or a group an
  adapter declares in its capabilities. Errors carry one of a closed list of codes
  (`error_codes/0`); an adapter's own message rides in `data.detail` as plain text, so no vendor
  type or id crosses. Params and results are checked against the schema's
  `<method>_params` and `<method>_result` definitions, which allow no field they don't name.
  """

  alias SymphonyElixir.Runner.SecretRedaction

  @schema_path Path.expand("../../../priv/ui_driver/protocol.schema.json", __DIR__)
  @external_resource @schema_path
  @document @schema_path |> File.read!() |> Jason.decode!()

  @version @document["protocol"]
  @oldest_version @document["oldest_protocol"]
  @handshake @document["handshake"]
  @cancel @document["cancel"]["method"]
  @ended @document["ended"]["method"]
  @methods @document["methods"]
  @variants @document["variants"]
  @error_numbers Map.new(@document["errors"], fn {name, %{"number" => number}} -> {String.to_atom(name), number} end)
  @codes_by_number Map.new(@error_numbers, fn {code, number} -> {number, code} end)

  @find_limit @document["definitions"]["find_result"]["properties"]["elements"]["allOf"] |> List.last() |> Map.fetch!("maxItems")

  @key {__MODULE__, :resolved}

  @typedoc "A method's name, such as `click`."
  @type method :: String.t()
  @typedoc "A code of the closed list: one the app's doing causes, or one of the call, the host or the adapter."
  @type error_code :: app_error_code() | :gap | :environment_fault | :invalid_params | :adapter_fault
  @type app_error_code :: :stale | :not_found | :timeout | :app_crashed | :not_shown
  @typedoc "An error as it reaches the QA tools: its code, the adapter's text, and the OS grant it lacks, if that is why."
  @type error :: %{required(:code) => error_code(), required(:detail) => String.t(), optional(:grant) => String.t()}
  @typedoc "A variant tool: its method, the param that asks for it, the one value of it that does (nil: any), and its group."
  @type variant :: %{method: method(), param: String.t(), value: String.t() | nil, group: String.t()}
  @type frame :: {:result, integer(), map()} | {:error, integer(), error()} | {:ended, ended()}

  @typedoc """
  How a relayed adapter ended, as its host agent says (the `$/ended` notification): its process's end,
  the last of its stderr, and whether its input had ended first (nil from an agent that does not say).
  """
  @type ended :: %{status: String.t(), stderr: String.t(), input_ended: boolean() | nil}

  @doc "The protocol version this side speaks."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc "The most elements a find describes; `more` says whether others matched too."
  @spec find_limit() :: pos_integer()
  def find_limit, do: @find_limit

  @doc "The oldest protocol version an adapter may speak."
  @spec oldest_version() :: pos_integer()
  def oldest_version, do: @oldest_version

  @doc "Whether an adapter speaking `protocol` is accepted: `oldest_version/0` to `version/0`."
  @spec accepts?(term()) :: boolean()
  def accepts?(protocol), do: is_integer(protocol) and protocol in @oldest_version..@version

  @doc "The first call of every session."
  @spec handshake() :: method()
  def handshake, do: @handshake

  @doc "The methods after the handshake, sorted."
  @spec methods() :: [method()]
  def methods, do: @methods |> Map.keys() |> Enum.sort()

  @doc "The `ui_*` tool a method serves."
  @spec tool(method()) :: String.t()
  def tool(method), do: @methods |> Map.fetch!(method) |> Map.fetch!("tool")

  @doc "The group a method belongs to: `core`, or a group an adapter declares."
  @spec group(method()) :: String.t()
  def group(method), do: @methods |> Map.fetch!(method) |> Map.fetch!("group")

  @doc "Every group, `core` first."
  @spec groups() :: [String.t()]
  def groups do
    declared = Enum.map(@methods, fn {_method, %{"group" => group}} -> group end) ++ Enum.map(@variants, fn {_name, %{"group" => group}} -> group end)
    ["core" | declared |> Enum.uniq() |> List.delete("core") |> Enum.sort()]
  end

  @doc """
  The variants: a tool called with one param that is a capability of its own, such as
  `ui_open.back`, by name, with the method, the param and the group, and the `value` of the param
  when only that value asks for it (`ui_look.crop`: target `crop`), else nil.
  """
  @spec variants() :: %{String.t() => variant()}
  def variants do
    Map.new(@variants, fn {name, variant} -> {name, %{method: variant["method"], param: variant["param"], value: variant["value"], group: variant["group"]}} end)
  end

  @doc """
  The variants a call of `method` with `params` asks for, sorted by name: those whose param has their `value`, or
  for one with none, any value other than nil and false (the adapters' `toolsOf` reads a request's
  params by the same rule).
  """
  @spec asked_variants(method(), map()) :: [String.t()]
  def asked_variants(method, params) do
    for {name, %{method: ^method} = variant} <- Enum.sort(variants()), asked?(variant.value, params[variant.param]), do: name
  end

  defp asked?(nil, given), do: given not in [nil, false]
  defp asked?(value, given), do: given == value

  @doc "The closed list of error codes an adapter answers with."
  @spec error_codes() :: [error_code()]
  def error_codes, do: @error_numbers |> Map.keys() |> Enum.sort()

  @doc "The JSON-RPC error number an error code is sent with."
  @spec error_number(error_code()) :: integer()
  def error_number(code), do: Map.fetch!(@error_numbers, code)

  @doc "One request line, newline included."
  @spec encode_request(integer(), method(), map()) :: binary()
  def encode_request(id, method, params), do: Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <> "\n"

  @doc """
  The notification line (newline included) that tells the adapter Symphony gave up on request `id`,
  so it runs no more of that call.
  """
  @spec encode_cancel(integer()) :: binary()
  def encode_cancel(id), do: Jason.encode!(%{"jsonrpc" => "2.0", "method" => @cancel, "params" => %{"id" => id}}) <> "\n"

  @doc """
  Reads one line from the adapter: a result or an error for a request id, or the `$/ended`
  notification its relaying host agent writes after its last line (`{:ended, ended}`). An error
  number outside the closed list is an `adapter_fault` that names it; only `detail` and `grant` of
  an error's data are kept.
  """
  @spec decode_frame(binary()) :: {:ok, frame()} | {:error, String.t()}
  def decode_frame(line) do
    case Jason.decode(line) do
      {:ok, %{"jsonrpc" => "2.0", "id" => id, "result" => result}} when is_integer(id) and is_map(result) ->
        {:ok, {:result, id, result}}

      {:ok, %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => number, "message" => message} = error}}
      when is_integer(id) and is_integer(number) and is_binary(message) ->
        {:ok, {:error, id, read_error(number, message, Map.get(error, "data"))}}

      {:ok, other} ->
        decode_ended(other, line)

      {:error, _reason} ->
        {:error, "not JSON: #{SecretRedaction.first_characters(line, 200)}"}
    end
  end

  # `input_ended` is a newer agent's: an older one leaves it out, and nothing is said of it.
  defp decode_ended(%{"jsonrpc" => "2.0", "method" => @ended, "params" => %{"status" => status, "stderr" => stderr} = params}, _line)
       when is_binary(status) and is_binary(stderr) do
    input_ended = if is_boolean(params["input_ended"]), do: params["input_ended"]
    {:ok, {:ended, %{status: status, stderr: stderr, input_ended: input_ended}}}
  end

  defp decode_ended(_other, line), do: {:error, "not a JSON-RPC response: #{SecretRedaction.first_characters(line, 200)}"}

  defp read_error(number, message, data) do
    data = if is_map(data), do: data, else: %{}
    detail = if is_binary(data["detail"]), do: data["detail"], else: message

    error =
      case Map.fetch(@codes_by_number, number) do
        {:ok, code} -> %{code: code, detail: detail}
        :error -> %{code: :adapter_fault, detail: "unknown error number #{number}: #{detail}"}
      end

    if is_binary(data["grant"]), do: Map.put(error, :grant, data["grant"]), else: error
  end

  @doc "Checks a method's params against its definition."
  @spec validate_params(method(), term()) :: :ok | {:error, [String.t()]}
  def validate_params(method, params), do: validate(method, "params", params)

  @doc "Checks a method's result against its definition."
  @spec validate_result(method(), term()) :: :ok | {:error, [String.t()]}
  def validate_result(method, result), do: validate(method, "result", result)

  defp validate(method, part, data) do
    if method == @handshake or Map.has_key?(@methods, method) do
      case ExJsonSchema.Validator.validate_fragment(resolved(), "#/definitions/#{method}_#{part}", data) do
        :ok -> :ok
        {:error, errors} -> {:error, Enum.map(errors, fn {message, path} -> "#{path}: #{message}" end)}
      end
    else
      {:error, ["#{method} is not a method of the protocol"]}
    end
  end

  defp resolved do
    case :persistent_term.get(@key, nil) do
      nil ->
        schema = ExJsonSchema.Schema.resolve(@document)
        :persistent_term.put(@key, schema)
        schema

      schema ->
        schema
    end
  end
end
