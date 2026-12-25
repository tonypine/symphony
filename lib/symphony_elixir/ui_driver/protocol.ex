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
  `<method>_params` and `<method>_result` definitions, which allow no field they don't name. A value
  outside a closed list is refused with the list, and a role outside it with the role to use instead; data
  that fits none of a definition's shapes, with what keeps it from the nearest.
  """

  alias ExJsonSchema.Validator.Error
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

  @roles @document["definitions"]["role"]["enum"]
  # What an adapter maps a platform's role outside the list to (`page_model.mjs` for a web page's).
  @role_to_use "A landmark (banner, navigation, main, region, search, form, contentinfo, complementary) is a group, " <>
                 "and an element with none of these roles is other"

  # A web page's own role names outside the list, each with the listed role the adapters show its
  # elements under (`page_model.mjs`): a call that names an element by one asks for that role.
  @listed_role_of %{
    "radio" => "other",
    "combobox" => "other",
    "figure" => "other",
    "separator" => "other",
    "progressbar" => "other",
    "meter" => "other",
    "slider" => "other",
    "radiogroup" => "other",
    "scrollbar" => "other",
    "tree" => "other",
    "treeitem" => "other",
    "treegrid" => "other",
    "tooltip" => "other",
    "searchbox" => "textbox",
    "spinbutton" => "textbox",
    "menubar" => "menu",
    "menuitemcheckbox" => "menuitem",
    "menuitemradio" => "menuitem",
    "listbox" => "list",
    "option" => "listitem",
    "gridcell" => "cell",
    "columnheader" => "cell",
    "rowheader" => "cell",
    "alertdialog" => "dialog",
    "img" => "image",
    "paragraph" => "text",
    "status" => "text",
    "alert" => "text",
    "note" => "text",
    "region" => "group",
    "form" => "group",
    "navigation" => "group",
    "main" => "group",
    "banner" => "group",
    "contentinfo" => "group",
    "complementary" => "group",
    "search" => "group",
    "toolbar" => "group",
    "tablist" => "group",
    "tabpanel" => "group",
    "grid" => "group",
    "table" => "group",
    "article" => "group",
    "document" => "group",
    "application" => "group"
  }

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

  @doc "The names of the keys that are no one character, as `key` takes them on every platform."
  @spec key_names() :: [String.t()]
  def key_names, do: @document["definitions"]["key_name"]["enum"]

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

  @doc """
  `params` with each element named by a web page's own role (`radio`, `figure`, `img`, a landmark) named by
  the listed role its elements are shown under. Any other name is left as it is, for the check to refuse.
  """
  @spec with_listed_roles(term()) :: term()
  def with_listed_roles(%{} = params) do
    Map.new(params, fn
      {"role", role} when is_map_key(@listed_role_of, role) -> {"role", @listed_role_of[role]}
      {field, value} -> {field, with_listed_roles(value)}
    end)
  end

  def with_listed_roles(params), do: params

  @doc "Checks a method's params against its definition."
  @spec validate_params(method(), term()) :: :ok | {:error, [String.t()]}
  def validate_params(method, params), do: validate(method, "params", params)

  @doc "Checks a method's result against its definition."
  @spec validate_result(method(), term()) :: :ok | {:error, [String.t()]}
  def validate_result(method, result), do: validate(method, "result", result)

  defp validate(method, part, data) do
    if method == @handshake or Map.has_key?(@methods, method) do
      definition = "#{method}_#{part}"

      case ExJsonSchema.Validator.validate_fragment(resolved(), "#/definitions/#{definition}", data, error_formatter: false) do
        :ok -> :ok
        {:error, errors} -> {:error, Enum.flat_map(errors, &problems(&1, @document["definitions"][definition], data))}
      end
    else
      {:error, ["#{method} is not a method of the protocol"]}
    end
  end

  # The validator says neither the value nor the list when a value is outside a closed list, nor, for a
  # definition of several shapes, that this is all that is wrong with the shape the data has.
  defp problems(%Error{error: %Error.Enum{}, path: path}, definition, data) do
    segments = path |> String.split("/") |> tl()
    value = Enum.reduce(segments, data, &value_at/2)

    for allowed <- definition |> lists_at(segments) |> Enum.uniq(), value not in allowed do
      role = if allowed == @roles, do: ". #{@role_to_use}"
      "#{path}: #{Jason.encode!(value)} is not one of #{Enum.join(allowed, ", ")}#{role}"
    end
  end

  defp problems(%Error{error: %{invalid: [_ | _] = shapes}}, definition, data) do
    unlisted = for %{errors: errors} <- shapes, Enum.all?(errors, &match?(%Error{error: %Error.Enum{}}, &1)), problem <- errors, do: problem

    if unlisted == [],
      do: nearest_shape_problems(shapes, definition, data),
      else: Enum.flat_map(unlisted, &problems(&1, definition, data))
  end

  defp problems(%Error{error: error, path: path}, _definition, _data), do: ["#{path}: #{error}"]

  # What keeps the data from the shape it is nearest to, the one it breaks the fewest rules of, for each such
  # shape: that none of the shapes matched tells nobody what to change.
  defp nearest_shape_problems(shapes, definition, data) do
    told = for %{errors: errors} <- shapes, do: Enum.flat_map(errors, &problems(&1, definition, data))
    fewest = told |> Enum.map(&length/1) |> Enum.min()
    [told |> Enum.filter(&(length(&1) == fewest)) |> Enum.map(&Enum.join(&1, "; ")) |> Enum.uniq() |> Enum.join(" Or ")]
  end

  defp value_at(segment, items) when is_list(items), do: Enum.at(items, String.to_integer(segment))
  defp value_at(segment, fields), do: Map.fetch!(fields, segment)

  # The closed lists the definition holds the value at a path to, in whichever of its shapes.
  defp lists_at(%{"$ref" => "#/definitions/" <> name}, segments), do: lists_at(@document["definitions"][name], segments)

  defp lists_at(node, segments) do
    shapes = Enum.flat_map(~w(oneOf anyOf allOf), &Map.get(node, &1, []))
    here(node, segments) ++ Enum.flat_map(shapes, &lists_at(&1, segments))
  end

  defp here(node, []), do: node |> Map.take(["enum"]) |> Map.values()

  defp here(node, [segment | rest]) do
    for below <- [node["properties"][segment], node["items"]], is_map(below), list <- lists_at(below, rest), do: list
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
