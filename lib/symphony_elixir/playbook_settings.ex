defmodule SymphonyElixir.PlaybookSettings do
  # Window sizes, in points: the least and most a size setting takes.
  @min_window_size 320
  @max_window_size 8192

  @moduledoc """
  Checks the QA target of a `macos_app` playbook, wherever `auto_review.playbooks` is set
  (`symphony.yml` or a repository's `WORKFLOW.md`): what every Mac app QA pass checks unless the
  ticket is about another appearance or size. `appearance` (`light` or `dark`, default `dark`) is
  the appearance QA launches the app in, and `window_width` and `window_height` (points, default
  2560×1440) the size QA sets the app's main window to before the first walkthrough step, where
  every step, screenshot and design check runs.

  The server a QA pass starts beside the app is a product of the repository's manifest
  (`app.needs`). A playbook's `dev_server` and `live` keys, its earlier descriptions, are refused
  here: `SymphonyElixir.Config.Migration.DevServerMove` takes them off when a file loads.

  Each size is a whole number of points from #{@min_window_size} to #{@max_window_size}.
  """

  @default_window {2560, 1440}
  @default_appearance "dark"
  @appearances ~w(light dark)
  @size_keys ~w(window_width window_height)

  @moved_keys ~w(dev_server live)

  @doc "The QA target's window size, in points, when the playbook names none."
  @spec default_window_size() :: {pos_integer(), pos_integer()}
  def default_window_size, do: @default_window

  @doc "The QA target's appearance when the playbook names none."
  @spec default_appearance() :: String.t()
  def default_appearance, do: @default_appearance

  @doc "The most points a window size setting, and a `ui_resize` size, takes."
  @spec max_window_size() :: pos_integer()
  def max_window_size, do: @max_window_size

  @doc "The appearances a playbook's QA target, and a launch, may name."
  @spec appearances() :: [String.t()]
  def appearances, do: @appearances

  @doc "The least points a window size setting, and a `ui_resize` size, takes."
  @spec min_window_size() :: pos_integer()
  def min_window_size, do: @min_window_size

  @doc """
  The QA target's window size of a playbook (atom or string keys), with the default for a size it
  does not name.
  """
  @spec window_size(map()) :: {pos_integer(), pos_integer()}
  def window_size(playbook) when is_map(playbook), do: size(playbook, "window", @default_window)

  @doc "The QA target's appearance of a playbook (atom or string keys), `dark` when it names none."
  @spec appearance(map()) :: String.t()
  def appearance(playbook) when is_map(playbook) do
    case playbook |> stringify_keys() |> Map.get("appearance") do
      appearance when appearance in @appearances -> appearance
      _other -> @default_appearance
    end
  end

  defp size(playbook, prefix, {default_width, default_height}) do
    playbook = stringify_keys(playbook)
    {dimension(playbook, prefix <> "_width", default_width), dimension(playbook, prefix <> "_height", default_height)}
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

  defp validate_sizes(path, playbook) do
    case Enum.find(@size_keys, &(not optional_size?(Map.get(playbook, &1)))) do
      nil -> :ok
      key -> {:error, "#{path}.#{key} must be a whole number of points from #{@min_window_size} to #{@max_window_size}"}
    end
  end

  defp optional_size?(value), do: is_nil(value) or (is_integer(value) and value >= @min_window_size and value <= @max_window_size)

  defp validate_appearance(_path, appearance) when is_nil(appearance) or appearance in @appearances, do: :ok
  defp validate_appearance(path, _appearance), do: {:error, "#{path}.appearance must be light or dark"}

  defp stringify_keys(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
end
