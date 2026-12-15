defmodule SymphonyElixir.PlaybookSettings do
  # Window sizes, in pixels of the QA screen: the least and most a size setting takes.
  @min_window_size 640
  @max_window_size 16_384
  # The QA screen's scale: every macOS host shows 2560×1440 points at 2 pixels each, 5120×2880.
  @pixels_per_point 2

  @moduledoc """
  Checks the QA target of a `macos_app` playbook, wherever `auto_review.playbooks` is set
  (`symphony.yml` or a repository's `WORKFLOW.md`): what every Mac app QA pass checks unless the
  ticket is about another appearance or size. `appearance` (`light` or `dark`, default `dark`) is
  the appearance QA launches the app in, and `window_width_pixels` and `window_height_pixels`
  (default 5120×2880) the size QA sets the app's main window to before the first walkthrough step,
  where every step, screenshot and design check runs.

  Sizes are in pixels of the QA screen, the unit every QA tool takes and answers, so a size reaches
  `ui_resize` as it is written. The QA screen shows #{@pixels_per_point} pixels per point, the unit a
  Mac app is laid out in: the default is the whole screen, 2560×1440 points. A size written before
  that, in points (`window_width` and `window_height`, or a plan check's `width` and `height`), is
  read as the same real size: `convert_playbook_sizes/1` and `window_pixels/1`, and a `symphony.yml`
  is rewritten (`SymphonyElixir.Config.Migration`).

  The server a QA pass starts beside the app is a product of the repository's manifest
  (`app.needs`). A playbook's `dev_server` and `live` keys, its earlier descriptions, are refused
  here: `SymphonyElixir.Config.Migration.DevServerMove` takes them off when a file loads.

  Each size is a whole number of pixels from #{@min_window_size} to #{@max_window_size}.
  """

  @default_window {5120, 2880}
  @default_appearance "dark"
  @appearances ~w(light dark)
  @size_keys ~w(window_width_pixels window_height_pixels)
  # The keys sizes had in points, and the pixel key each became.
  @point_keys %{"window_width" => "window_width_pixels", "window_height" => "window_height_pixels"}

  @moved_keys ~w(dev_server live)

  @doc "The QA target's window size, in pixels, when the playbook names none."
  @spec default_window_size() :: {pos_integer(), pos_integer()}
  def default_window_size, do: @default_window

  @doc "The QA target's appearance when the playbook names none."
  @spec default_appearance() :: String.t()
  def default_appearance, do: @default_appearance

  @doc "The most pixels a window size setting, and a `ui_resize` size, takes."
  @spec max_window_size() :: pos_integer()
  def max_window_size, do: @max_window_size

  @doc "The appearances a playbook's QA target, and a launch, may name."
  @spec appearances() :: [String.t()]
  def appearances, do: @appearances

  @doc "The least pixels a window size setting, and a `ui_resize` size, takes."
  @spec min_window_size() :: pos_integer()
  def min_window_size, do: @min_window_size

  @doc "The pixels the QA screen shows per point, the unit a Mac app is laid out in."
  @spec pixels_per_point() :: pos_integer()
  def pixels_per_point, do: @pixels_per_point

  @doc """
  The window of a plan check's setting, in pixels: as it was given, or converted from the points
  (`width`, `height`) of a plan written before. Nil for anything else. Atom or string keys.
  """
  @spec window_pixels(term()) :: %{width_pixels: pos_integer(), height_pixels: pos_integer()} | nil
  def window_pixels(%{} = window) do
    case stringify_keys(window) do
      %{"width_pixels" => width, "height_pixels" => height} -> %{width_pixels: width, height_pixels: height}
      %{"width" => width, "height" => height} -> %{width_pixels: to_pixels(width), height_pixels: to_pixels(height)}
      _other -> nil
    end
  end

  def window_pixels(_window), do: nil

  defp to_pixels(points), do: points * @pixels_per_point

  @doc """
  `config` (string keys) with each playbook size written in points under its pixel key, so an
  older `WORKFLOW.md` keeps meaning the same window. A pixel key already there stays.
  """
  @spec convert_playbook_sizes(map()) :: map()
  def convert_playbook_sizes(%{"auto_review" => %{"playbooks" => %{} = playbooks} = auto_review} = config) do
    playbooks = Map.new(playbooks, fn {kind, playbook} -> {kind, if(is_map(playbook), do: convert_sizes(playbook), else: playbook)} end)
    %{config | "auto_review" => %{auto_review | "playbooks" => playbooks}}
  end

  def convert_playbook_sizes(config), do: config

  defp convert_sizes(playbook) do
    Enum.reduce(@point_keys, playbook, fn {point_key, pixel_key}, playbook ->
      case Map.pop(playbook, point_key, :missing) do
        {:missing, playbook} -> playbook
        {points, playbook} when is_integer(points) -> Map.put_new(playbook, pixel_key, to_pixels(points))
        {other, playbook} -> Map.put_new(playbook, pixel_key, other)
      end
    end)
  end

  @doc """
  The QA target's window size of a playbook (atom or string keys), with the default for a size it
  does not name.
  """
  @spec window_size(map()) :: {pos_integer(), pos_integer()}
  def window_size(playbook) when is_map(playbook) do
    {default_width, default_height} = @default_window
    playbook = stringify_keys(playbook)
    {dimension(playbook, "window_width_pixels", default_width), dimension(playbook, "window_height_pixels", default_height)}
  end

  @doc "The QA target's appearance of a playbook (atom or string keys), `dark` when it names none."
  @spec appearance(map()) :: String.t()
  def appearance(playbook) when is_map(playbook) do
    case playbook |> stringify_keys() |> Map.get("appearance") do
      appearance when appearance in @appearances -> appearance
      _other -> @default_appearance
    end
  end

  defp dimension(playbook, key, default) do
    case Map.get(playbook, key) do
      value when is_integer(value) and value >= @min_window_size and value <= @max_window_size -> value
      _other -> default
    end
  end

  @doc """
  Checks every playbook's QA target, naming the first key that is wrong, and refuses the removed
  `dev_server` and `live`. A playbook that is not a map is left to the caller.
  """
  @spec validate(term()) :: :ok | {:error, String.t()}
  def validate(playbooks) when is_map(playbooks) do
    playbooks
    |> Enum.sort_by(fn {kind, _playbook} -> to_string(kind) end)
    |> Enum.find_value(:ok, fn
      {kind, playbook} when is_map(playbook) ->
        case validate_playbook("auto_review.playbooks.#{kind}", stringify_keys(playbook)) do
          :ok -> nil
          error -> error
        end

      _other ->
        nil
    end)
  end

  def validate(_playbooks), do: :ok

  defp validate_playbook(path, playbook) do
    with :ok <- validate_moved(path, playbook),
         :ok <- validate_point_sizes(path, playbook),
         :ok <- validate_sizes(path, playbook) do
      validate_appearance(path, Map.get(playbook, "appearance"))
    end
  end

  defp validate_moved(path, playbook) do
    case Enum.find(@moved_keys, &Map.has_key?(playbook, &1)) do
      nil -> :ok
      key -> {:error, "#{path}.#{key} is gone: the server a QA pass starts is a product of the repo manifest (app.needs)"}
    end
  end

  defp validate_point_sizes(path, playbook) do
    case Enum.find(Map.keys(@point_keys), &Map.has_key?(playbook, &1)) do
      nil -> :ok
      key -> {:error, "#{path}.#{key} is gone: the size is in pixels now, #{@point_keys[key]}, #{@pixels_per_point} for each point"}
    end
  end

  defp validate_sizes(path, playbook) do
    case Enum.find(@size_keys, &(not optional_size?(Map.get(playbook, &1)))) do
      nil -> :ok
      key -> {:error, "#{path}.#{key} must be a whole number of pixels from #{@min_window_size} to #{@max_window_size}"}
    end
  end

  defp optional_size?(value), do: is_nil(value) or (is_integer(value) and value >= @min_window_size and value <= @max_window_size)

  defp validate_appearance(_path, appearance) when is_nil(appearance) or appearance in @appearances, do: :ok
  defp validate_appearance(path, _appearance), do: {:error, "#{path}.appearance must be light or dark"}

  defp stringify_keys(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
end
