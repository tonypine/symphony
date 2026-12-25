defmodule SymphonyElixir.Runner.UiPictureTarget do
  @moduledoc """
  What a QA tool's picture shows: the app's `window`, a `crop` (one region) or the whole `screen`.
  The choice is the agent's and is never assumed: `ui_look` takes it in `target`, and a tool that
  acts on the app takes it in `look` when the agent wants the view the action left. `crop`, the
  region, is given with the target `crop` and only with it.

  A call that names no target, another word, or a region that is none is refused here, before the
  app is acted on and before any schema reads it, so the agent reads what is wrong, what each
  target is for and a call that works.
  """

  @targets ~w(window crop screen)
  @sides ~w(x y width height)

  alias SymphonyElixir.ToolNames

  @guide "`window`: the app as a user sees it, with its open sheets and menus; the usual choice, and QA evidence. " <>
           "`crop`: one detail at full resolution, with its region in `crop`: {x, y, width, height}, in px, an element's frame as it was answered, below a web page's fold too. " <>
           "`screen`: everything on the screen, only when what is outside the app's window matters."

  @doc "The targets, the usual one first."
  @spec targets() :: [String.t()]
  def targets, do: @targets

  @doc "What each target shows and when it fits, as the tools' descriptions and refusals say it."
  @spec guide() :: String.t()
  def guide, do: @guide

  @doc """
  The target of a call of `tool`, read from its `param` (`target` of `ui_look`, `look` of an acting
  tool) and `crop`: `{:ok, params}` with a look's `target` and `crop`, `{:ok, nil}` when an acting
  tool asks for no picture, or `{:error, message}`.
  """
  @spec read(String.t(), String.t(), map()) :: {:ok, map() | nil} | {:error, String.t()}
  def read(tool, param, arguments) do
    case {arguments[param], arguments["crop"]} do
      {nil, nil} when param == "look" -> {:ok, nil}
      {false, nil} when param == "look" -> {:ok, nil}
      {"crop", region} -> read_region(tool, param, arguments, region)
      {target, nil} when target in @targets -> {:ok, %{"target" => target}}
      {target, _region} when target in @targets -> refuse(tool, param, arguments, "`crop` is a region, and `#{param}` is `#{target}`, which takes none.")
      {nil, _none_or_region} -> refuse(tool, param, arguments, "`#{param}` is missing: every picture says what it shows.")
      {other, _none_or_region} -> refuse(tool, param, arguments, "`#{param}` is #{Jason.encode!(other)}, which is not what a picture can show.")
    end
  end

  defp read_region(tool, param, arguments, region) do
    if region?(region),
      do: {:ok, %{"target" => "crop", "crop" => Map.take(region, @sides)}},
      else: refuse(tool, param, arguments, "`#{param}` is `crop`, and `crop` #{region_problem(region)}.")
  end

  defp region?(region), do: is_map(region) and Enum.all?(@sides, &is_number(region[&1])) and region["width"] > 0 and region["height"] > 0

  defp region_problem(nil), do: "is missing: it is the region to show, {x, y, width, height}"
  defp region_problem(region), do: "is #{Jason.encode!(region)}, not a region: {x, y, width, height}, four numbers, with a width and a height above 0"

  defp refuse(tool, param, arguments, problem) do
    kept = Map.drop(arguments, [param, "crop"])
    region = %{"x" => 200, "y" => 120, "width" => 800, "height" => 400}

    {:error,
     "#{problem} No picture was taken and nothing was done. Choose one: #{@guide} " <>
       "For example #{ToolNames.marker_or_given(tool)} #{Jason.encode!(Map.put(kept, param, "window"))}, or #{ToolNames.marker_or_given(tool)} #{Jason.encode!(Map.merge(kept, %{param => "crop", "crop" => region}))}."}
  end
end
