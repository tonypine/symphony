defmodule SymphonyElixir.Runner.UiLogs do
  @moduledoc """
  What `ui_logs` answers of an app's log entries: by default an answer an agent reads in one call, at
  most about 20 KB. An agent's harness sets a longer one aside in a file, which the agent then has to take
  apart by hand.

  The errors and warnings come first into it, then the newest entries of each source in turn, so an app
  environment that prints a lot never hides the page's console; they are answered in the order they were
  logged. What did not fit is counted by level and by source (`left_out`), with how to ask for it (`more`).
  `level`, `source` and `text` narrow the entries, and `all` answers every one that matches, whole.
  """

  @answer_bytes 20_000
  # The most characters of one entry's text, so that one long line leaves room for others.
  @text_characters 2_000
  # From the least to the worst (protocol.schema.json, logs_result).
  @levels ~w(debug info warning error)
  @arguments ~w(level source text all)
  @usage "It takes `level` (#{Enum.join(@levels, ", ")}: that one and worse), `source`, `text` (words the entry holds) and `all: true`, each optional. " <>
           ~s|For example {{tool:ui_logs}} {"level":"warning"}.|

  @typedoc "One log entry, as an adapter gives it: its `level`, its `text` and its `source`."
  @type entry :: %{String.t() => String.t()}

  @doc "The tool's input properties."
  @spec properties() :: map()
  def properties do
    %{
      "level" => %{"type" => "string", "enum" => @levels, "description" => "Only the entries of this level and worse."},
      "source" => %{"type" => "string", "description" => "Only the entries of this source, as an entry names it: console, page, or app:<part> for what a part of the app environment printed."},
      "text" => %{"type" => "string", "description" => "Only the entries whose text holds this, whatever its case."},
      "all" => %{"type" => "boolean", "description" => "Every entry that matches, each whole, however long the answer is."}
    }
  end

  @doc "What is wrong with a call's `arguments`, in words with a call that works; nil when nothing is."
  @spec problem(map()) :: String.t() | nil
  def problem(arguments) do
    unknown = arguments |> Map.drop(@arguments) |> Map.keys() |> Enum.sort()

    problem =
      cond do
        unknown != [] -> "{{tool:ui_logs}} takes no #{Enum.map_join(unknown, ", ", &"`#{&1}`")}."
        Map.get(arguments, "level") not in [nil | @levels] -> "`level` is #{Jason.encode!(arguments["level"])}."
        not is_boolean(Map.get(arguments, "all", false)) -> "`all` is #{Jason.encode!(arguments["all"])}, not true or false."
        named = Enum.find(~w(source text), &(not is_binary(Map.get(arguments, &1, "")))) -> "`#{named}` is #{Jason.encode!(arguments[named])}, not a string."
        true -> nil
      end

    if problem, do: "#{problem} #{@usage}"
  end

  @doc "The answer for `entries`, in the order they were logged, as the call's `arguments` ask (`problem/1` found nothing in them)."
  @spec answer([entry()], map()) :: map()
  def answer(entries, arguments) do
    case Enum.filter(entries, &matches?(&1, arguments)) do
      [] when entries != [] ->
        %{"entries" => [], "none_matched" => "None of the #{length(entries)} entries matches. They come from #{entries |> Enum.map(& &1["source"]) |> Enum.uniq() |> Enum.join(", ")}."}

      matching ->
        if arguments["all"] == true, do: %{"entries" => matching}, else: readable(matching)
    end
  end

  defp matches?(entry, arguments) do
    severity(entry) >= severity(%{"level" => arguments["level"] || hd(@levels)}) and
      arguments["source"] in [nil, entry["source"]] and
      String.contains?(String.downcase(entry["text"]), String.downcase(arguments["text"] || ""))
  end

  defp severity(%{"level" => level}), do: Enum.find_index(@levels, &(&1 == level))

  defp readable(entries) do
    {shown, left_out} = entries |> Enum.map(&cut/1) |> Enum.with_index() |> by_worth() |> fitting()
    answer = %{"entries" => shown |> Enum.sort_by(&elem(&1, 1)) |> Enum.map(&elem(&1, 0))}
    if left_out == [], do: answer, else: Map.merge(answer, told(Enum.map(left_out, &elem(&1, 0))))
  end

  # The errors and warnings first, then the rest; of each, the newest of every source in turn.
  defp by_worth(numbered) do
    numbered
    |> Enum.reverse()
    |> Enum.group_by(fn {entry, _number} -> {if(entry["level"] in ~w(error warning), do: 0, else: 1), entry["source"]} end)
    |> Enum.flat_map(fn {{worth, _source}, newest_first} -> Enum.with_index(newest_first, &{{worth, &2}, &1}) end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp fitting(numbered) do
    sizes = Enum.scan(numbered, 0, fn {entry, _number}, size -> size + byte_size(Jason.encode!(entry)) end)
    Enum.split(numbered, Enum.count(sizes, &(&1 <= @answer_bytes)))
  end

  defp cut(%{"text" => text} = entry) do
    case String.length(text) - @text_characters do
      over when over > 0 -> %{entry | "text" => "#{String.slice(text, 0, @text_characters)}… (#{over} more characters: ask with `all`)"}
      _fits -> entry
    end
  end

  defp told(left_out) do
    %{
      "left_out" => %{
        "entries" => length(left_out),
        "levels" => Enum.frequencies_by(left_out, & &1["level"]),
        "sources" => Enum.frequencies_by(left_out, &(&1["source"] || "unnamed"))
      },
      "more" =>
        "The answer holds the errors and warnings first, then the newest entries of each source, as many as fit. " <>
          "Ask for others by `level`, `source` or `text`, or with `all: true` for every one, whole, in a long answer."
    }
  end
end
