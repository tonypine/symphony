defmodule SymphonyElixir.UiDriver.Element do
  @moduledoc """
  One element of a view, as every UI adapter reports it, whatever the platform.

  `role` is one of a closed list (`roles/0`), with ARIA as the reference: an adapter maps its
  platform's roles to it, so `"AXButton"` or `"android.widget.Button"` is refused. `test_id` is
  the element's test id as the adapter resolved it (on web the attribute the target names,
  `accessibilityIdentifier` on macOS, `resource-id` on Android). `frame` is `{x, y, width, height}`
  in px. `url` is where a link goes or the file an image shows, `opens_new_tab` says a link opens another tab, and
  `placeholder` is what an empty field shows of what to type: each only where the platform says it. `handle` is opaque and good for as long
  as its element is in the app, or, where the platform can't tell the element itself, until the view changes: then it is `stale`. The state `current` is the web's (`aria-current`): the page marks the element as the current one of its
  set, as a navigation's link to the open page, which is not `selected`. No field outside these crosses.
  """

  @roles ~w(button link textbox checkbox switch menu menuitem list listitem row cell tab dialog image heading text group window other)a
  @states ~w(enabled selected current focused expanded checked visible out_of_view)a
  @role_names Map.new(@roles, &{Atom.to_string(&1), &1})
  @state_names Map.new(@states, &{Atom.to_string(&1), &1})
  @fields ~w(role name test_id text value url opens_new_tab placeholder states frame handle children)

  @enforce_keys [:role, :frame, :handle]
  defstruct [:role, :name, :test_id, :text, :value, :url, :placeholder, :frame, :handle, opens_new_tab: false, states: MapSet.new(), children: []]

  @type role ::
          :button
          | :link
          | :textbox
          | :checkbox
          | :switch
          | :menu
          | :menuitem
          | :list
          | :listitem
          | :row
          | :cell
          | :tab
          | :dialog
          | :image
          | :heading
          | :text
          | :group
          | :window
          | :other
  @type state :: :enabled | :selected | :current | :focused | :expanded | :checked | :visible | :out_of_view
  @type t :: %__MODULE__{
          role: role(),
          name: String.t() | nil,
          test_id: String.t() | nil,
          text: String.t() | nil,
          value: String.t() | number() | boolean() | nil,
          url: String.t() | nil,
          opens_new_tab: boolean(),
          placeholder: String.t() | nil,
          states: MapSet.t(state()),
          frame: {number(), number(), number(), number()},
          handle: String.t(),
          children: [t()]
        }

  @doc "Whether an `element`, as an adapter answers it, is shown: in view, or scrolled out of it. One that says no states is taken as shown."
  @spec shown?(%{String.t() => term()}) :: boolean()
  def shown?(%{"states" => states}) when is_list(states), do: "visible" in states or "out_of_view" in states
  def shown?(_element), do: true

  @doc "The closed list of roles."
  @spec roles() :: [role()]
  def roles, do: @roles

  @doc "The closed list of states."
  @spec states() :: [state()]
  def states, do: @states

  @doc "Reads an element, and its children, from the protocol's JSON."
  @spec from_wire(term()) :: {:ok, t()} | {:error, {:invalid, String.t()}}
  def from_wire(wire), do: read(wire, "element")

  defp read(wire, path) when is_map(wire) do
    with :ok <- known_fields(wire, path),
         {:ok, role} <- role(wire["role"], path),
         {:ok, handle} <- handle(wire["handle"], path),
         {:ok, frame} <- frame(wire["frame"], path),
         {:ok, states} <- states(wire["states"], path),
         {:ok, name} <- optional_string(wire, "name", path),
         {:ok, test_id} <- optional_string(wire, "test_id", path),
         {:ok, text} <- optional_string(wire, "text", path),
         {:ok, value} <- value(wire["value"], path),
         {:ok, url} <- optional_string(wire, "url", path),
         {:ok, placeholder} <- optional_string(wire, "placeholder", path),
         {:ok, children} <- children(Map.get(wire, "children", []), path) do
      {:ok,
       %__MODULE__{
         role: role,
         name: name,
         test_id: test_id,
         text: text,
         value: value,
         url: url,
         opens_new_tab: wire["opens_new_tab"] == true,
         placeholder: placeholder,
         states: states,
         frame: frame,
         handle: handle,
         children: children
       }}
    end
  end

  defp read(_wire, path), do: invalid(path, "is not an object")

  defp known_fields(wire, path) do
    case Enum.sort(Map.keys(wire) -- @fields) do
      [] -> :ok
      unknown -> invalid(path, "has fields the protocol does not name: #{Enum.join(unknown, ", ")}")
    end
  end

  defp role(name, path) do
    case Map.fetch(@role_names, name) do
      {:ok, role} -> {:ok, role}
      :error -> invalid(path, "role #{inspect(name)} is not one of: #{Enum.join(@roles, ", ")}")
    end
  end

  defp handle(handle, _path) when is_binary(handle) and handle != "", do: {:ok, handle}
  defp handle(_handle, path), do: invalid(path, "has no handle")

  defp frame(%{"x" => x, "y" => y, "width" => width, "height" => height} = frame, path) when map_size(frame) == 4 do
    if Enum.all?([x, y, width, height], &is_number/1) and width >= 0 and height >= 0,
      do: {:ok, {x, y, width, height}},
      else: invalid(path, "frame is not x, y and a width and height of at least 0")
  end

  defp frame(_frame, path), do: invalid(path, "frame is not an object of x, y, width and height")

  defp states(names, path) when is_list(names) do
    Enum.reduce_while(names, {:ok, MapSet.new()}, fn name, {:ok, states} ->
      case Map.fetch(@state_names, name) do
        {:ok, state} -> {:cont, {:ok, MapSet.put(states, state)}}
        :error -> {:halt, invalid(path, "state #{inspect(name)} is not one of: #{Enum.join(@states, ", ")}")}
      end
    end)
  end

  defp states(_names, path), do: invalid(path, "states is not a list")

  defp optional_string(wire, field, path) do
    case Map.get(wire, field) do
      value when is_binary(value) or is_nil(value) -> {:ok, value}
      _other -> invalid(path, "#{field} is not text")
    end
  end

  defp value(value, _path) when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value), do: {:ok, value}
  defp value(_value, path), do: invalid(path, "value is not text, a number or a boolean")

  defp children(children, path) when is_list(children) do
    children
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {child, index}, {:ok, read} ->
      case read(child, "#{path}.children[#{index}]") do
        {:ok, element} -> {:cont, {:ok, [element | read]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, read} -> {:ok, Enum.reverse(read)}
      error -> error
    end
  end

  defp children(_children, path), do: invalid(path, "children is not a list")

  defp invalid(path, message), do: {:error, {:invalid, "#{path} #{message}"}}
end
