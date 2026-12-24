defmodule SymphonyElixir.Runner.UiElementArguments do
  @moduledoc """
  How a QA tool's call names the elements it is about: by a target (`target`, or a drag's `from` and `to`),
  which is a handle, a point or a locator, or by a handle alone (`within`, `handle`, `handles`, `reveal`).

  A handle written where a target goes, and one written as a target's `{handle}` where a handle goes, say
  which element they mean and are taken, as is the JSON of either in a string. Anything else that names none is refused here, before any schema reads
  it, so the agent reads what is wrong and what a call takes. A number is never read as a handle: 9.10 and 9.1
  are one number and two handles.
  """

  @target_params %{
    "ui_click" => ["target"],
    "ui_type" => ["target"],
    "ui_scroll" => ["target"],
    "ui_hover" => ["target"],
    "ui_context_menu" => ["target"],
    "ui_select" => ["target"],
    "ui_upload" => ["target"],
    "ui_drag" => ["from", "to"]
  }
  @handle_params %{
    "ui_find" => ["within"],
    "ui_look" => ["within"],
    "ui_wait_for" => ["within"],
    "ui_read" => ["handle"],
    "ui_scroll" => ["reveal"]
  }
  @locator_fields ~w(role name test_id text within)

  @handle_usage ~s|A handle is a string, exactly as the answer that gave it has it, such as "9.51".|
  @target_usage ~s|A target is one of: {"handle":"9.51"}, a string, exactly as the answer that gave it has it; | <>
                  ~s|{"point":{"x":10,"y":20}}, in px; or a locator, as {{tool:ui_find}} takes it, such as {"role":"button","name":"Save"}.|

  @doc "The arguments of a call of `tool` with each element named as the tools read it, or what is wrong with one and what it takes."
  @spec read(String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def read(tool, arguments) do
    targets = for param <- Map.get(@target_params, tool, []), do: {param, &read_target/2}
    handles = for param <- Map.get(@handle_params, tool, []), do: {param, &read_handle/2}
    lists = if tool == "ui_measure", do: [{"handles", &read_handles/2}], else: []

    # Null is not given.
    {given, null} = Enum.split_with(targets ++ handles ++ lists, fn {param, _reader} -> arguments[param] != nil end)
    arguments = Map.drop(arguments, Enum.map(null, &elem(&1, 0)))

    Enum.reduce_while(given, {:ok, arguments}, fn {param, reader}, {:ok, arguments} ->
      case reader.(arguments[param], param) do
        {:ok, read} -> {:cont, {:ok, Map.put(arguments, param, read)}}
        refused -> {:halt, refused}
      end
    end)
  end

  defp read_handle(handle, param) when is_binary(handle) do
    case Jason.decode(handle) do
      {:ok, %{} = target} -> read_handle(target, param)
      _handle -> {:ok, handle}
    end
  end

  defp read_handle(%{"handle" => handle} = target, _param) when is_binary(handle) and map_size(target) == 1, do: {:ok, handle}
  defp read_handle(other, param), do: {:error, "`#{param}` is #{told(other)}. #{@handle_usage}"}

  defp read_handles(handles, param) when is_list(handles) do
    Enum.reduce_while(handles, {:ok, []}, fn handle, {:ok, read} ->
      case read_handle(handle, "#{param}[#{length(read)}]") do
        {:ok, handle} -> {:cont, {:ok, read ++ [handle]}}
        refused -> {:halt, refused}
      end
    end)
  end

  defp read_handles(other, param), do: with({:ok, handle} <- read_handle(other, param), do: {:ok, [handle]})

  defp read_target(handle, param) when is_binary(handle) do
    case Jason.decode(handle) do
      {:ok, %{} = target} -> read_target(target, param)
      _handle -> {:ok, %{"handle" => handle}}
    end
  end

  defp read_target(%{"handle" => handle} = target, param) do
    cond do
      not is_binary(handle) -> {:error, "`#{param}`'s `handle` is #{told(handle)}. #{@target_usage}"}
      map_size(target) > 1 -> refused_target(target, param, "which names its element more than one way")
      true -> {:ok, target}
    end
  end

  defp read_target(%{"point" => point} = target, param) do
    case point do
      %{"x" => x, "y" => y} when is_number(x) and is_number(y) and map_size(point) == 2 and map_size(target) == 1 ->
        {:ok, target}

      _no_point ->
        refused_target(target, param, "which is no point")
    end
  end

  defp read_target(%{} = locator, param) do
    cond do
      not Enum.any?(@locator_fields, &is_map_key(locator, &1)) -> refused_target(locator, param, "which names no element")
      is_nil(locator["within"]) -> {:ok, Map.delete(locator, "within")}
      true -> with {:ok, within} <- read_handle(locator["within"], "#{param}.within"), do: {:ok, %{locator | "within" => within}}
    end
  end

  defp read_target(other, param), do: {:error, "`#{param}` is #{told(other)}. #{@target_usage}"}

  defp refused_target(target, param, problem), do: {:error, "`#{param}` is #{Jason.encode!(target)}, #{problem}. #{@target_usage}"}

  # A number is told as one alone: its digits need not be the handle's.
  defp told(number) when is_number(number), do: "a number"
  defp told(other), do: Jason.encode!(other)
end
