defmodule SymphonyElixir.QaPages do
  @moduledoc """
  The pages of Symphony.app's window a QA walk opens the app on (`page`), and the ticket page it
  opens on (`ticket`): the app reads them from `SYMPHONY_BAR_QA_OPEN_VIEW` and
  `SYMPHONY_BAR_QA_OPEN_TICKET` at launch (`macos/Sources/SymphonyBarCore/QAMode.swift`), which
  the product's `page` and `ticket` launch settings set (`ui_start_app`).

  The list mirrors the app's `SymphonyView` (name and title, in sidebar order); a test reads the
  Swift enum, so the two cannot drift apart. A page is named by its name (`overview`) or its title
  (`Home`), whatever the case.

  A QA plan's check names where its walk starts as data, its setting's `page` (`t:start/0`): a
  page of the window (`%{view: "tickets"}`), a ticket's page (`%{ticket: "SHOP-410"}`), or a
  ticket's page over a page (both). `start/1` reads it, and reads a plan written before it, whose
  `page` was free text ("Tickets", "the Home page", "TP-12's page"), into the same shape with
  `place/1`: a ticket identifier in the text is that ticket's page, else a page's name or title,
  with a leading "the" and a trailing "page" or "tab" left out. Text that names neither is
  `:unknown`, no start place: that walk opens the app on its first page.
  """

  alias SymphonyElixir.PlaybookSettings

  @pages [
    {"inbox", "Inbox"},
    {"overview", "Home"},
    {"journal", "Journal"},
    {"initiatives", "Initiatives"},
    {"tickets", "Tickets"},
    {"quality", "Quality"},
    {"usage", "Usage"},
    {"shipped", "Shipped"},
    {"audit", "Audit"},
    {"setup", "Setup"},
    {"repos", "Repos"},
    {"runs", "Runs"},
    {"providers", "Providers"},
    {"diagnostics", "Diagnostics"},
    {"settings", "Settings"}
  ]

  @ticket ~r/\b([A-Za-z][A-Za-z0-9]*-[0-9]+)\b/
  @ticket_only ~r/^[A-Za-z][A-Za-z0-9]*-[0-9]+$/

  @typedoc "Where a QA walk starts: a page of the window by its name (`view`), a ticket's page by its identifier (`ticket`), or both."
  @type start :: %{optional(:view) => String.t(), optional(:ticket) => String.t()}

  @typedoc "A page of the window: its name, as the app reads it, and its title, as its sidebar shows it."
  @type page :: %{name: String.t(), title: String.t()}

  @doc "Every page of the window, in sidebar order."
  @spec all() :: [page()]
  def all, do: Enum.map(@pages, fn {name, title} -> %{name: name, title: title} end)

  @doc "The pages, as a tool error lists them: `overview` (Home), `tickets` (Tickets), …"
  @spec listing() :: String.t()
  def listing, do: Enum.map_join(@pages, ", ", fn {name, title} -> "`#{name}` (#{title})" end)

  @doc "The page `text` names by its name or title, whatever the case and surrounding spaces; `:error` for none."
  @spec named(String.t()) :: {:ok, page()} | :error
  def named(text) when is_binary(text) do
    wanted = text |> String.trim() |> String.downcase()

    case Enum.find(@pages, fn {name, title} -> wanted in [name, String.downcase(title)] end) do
      {name, title} -> {:ok, %{name: name, title: title}}
      nil -> :error
    end
  end

  @doc "Whether `text` is a ticket identifier, such as `TP-12`."
  @spec ticket?(term()) :: boolean()
  def ticket?(text) when is_binary(text), do: Regex.match?(@ticket_only, text)
  def ticket?(_text), do: false

  @doc """
  Where a plan's setting `page` opens the app: `{:ticket, identifier}` when it names a ticket,
  `{:page, page}` when it names a page of the window, else `:unknown`.
  """
  @spec place(term()) :: {:ticket, String.t()} | {:page, page()} | :unknown
  def place(text) when is_binary(text) do
    with nil <- Regex.run(@ticket, text),
         {:ok, page} <- text |> bare() |> named() do
      {:page, page}
    else
      [_match, identifier] -> {:ticket, String.upcase(identifier)}
      :error -> :unknown
    end
  end

  def place(_text), do: :unknown

  @doc """
  Where a plan's setting `page` starts the walk (`t:start/0`), or nil when it names nowhere
  Symphony can open: the data (`view` and `ticket`, atom or string keys; a `view` by its name or
  title, stored as its name, a `ticket` upper case, anything else left out), or the free text of a
  plan written before it, read with `place/1`.
  """
  @spec start(term()) :: start() | nil
  def start(text) when is_binary(text) do
    case place(text) do
      {:ticket, identifier} -> %{ticket: identifier}
      {:page, %{name: name}} -> %{view: name}
      :unknown -> nil
    end
  end

  def start(%{} = page) do
    view =
      with text when is_binary(text) <- value(page, :view),
           {:ok, %{name: name}} <- named(text),
           do: name,
           else: (_none -> nil)

    ticket =
      with text when is_binary(text) <- value(page, :ticket),
           true <- ticket?(String.trim(text)),
           do: text |> String.trim() |> String.upcase(),
           else: (_none -> nil)

    case Map.reject(%{view: view, ticket: ticket}, fn {_key, value} -> is_nil(value) end) do
      empty when map_size(empty) == 0 -> nil
      start -> start
    end
  end

  def start(_page), do: nil

  @doc """
  A plan check's `setting` as plans write it now: its `page` read into a start place (`start/1`),
  since a stored setting's may be free text, and its `window` in pixels, since a stored one's may be
  in points (`SymphonyElixir.PlaybookSettings.window_pixels/1`). A page that names nowhere, and
  anything not a setting, is left as it is.
  """
  @spec started(term()) :: term()
  def started(%{} = setting) do
    setting
    |> read_field(:page, &start/1)
    |> read_field(:window, &PlaybookSettings.window_pixels/1)
  end

  def started(setting), do: setting

  defp read_field(setting, field, read) do
    key = if Map.has_key?(setting, Atom.to_string(field)), do: Atom.to_string(field), else: field

    case read.(Map.get(setting, key)) do
      nil -> setting
      value -> Map.put(setting, key, value)
    end
  end

  @doc "How a start place reads to a person: `Tickets`, `SHOP-410's page`, `SHOP-410's page over Tickets`."
  @spec start_text(start()) :: String.t()
  def start_text(%{ticket: ticket, view: view}), do: "#{ticket}'s page over #{title(view)}"
  def start_text(%{ticket: ticket}), do: "#{ticket}'s page"
  def start_text(%{view: view}), do: title(view)

  defp title(view) do
    {:ok, %{title: title}} = named(view)
    title
  end

  defp value(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp bare(text) do
    text
    |> String.trim()
    |> String.replace(~r/^the\s+/i, "")
    |> String.replace(~r/\s+(page|tab)$/i, "")
  end
end
