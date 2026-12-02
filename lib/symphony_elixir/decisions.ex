defmodule SymphonyElixir.Decisions do
  @moduledoc """
  A ticket's decisions: the answers a person gave to its decision requests and the rulings they
  recorded, kept on the ticket's store record (`SymphonyElixir.TicketState`'s `decisions`, kept by
  `SymphonyElixir.RunStore`) so the reviewer, QA and later runs honour them instead of raising the
  same question again. The record is the only place a decision lives: nothing writes a decision into
  the ticket's Linear description, and nothing reads one from it.

  Each decision carries the id of the request it answers (`key`), the date, the request's title and
  question, the answer and what it means for scope (`scope/1`), and, when the answer picked an option
  that unlocks agent-protected paths (`SymphonyElixir.PathUnlock`), those paths (`unlocks`), which
  `PathUnlock.grants/1` reads from the record. Recording the same answer again changes nothing.

  A decision is recorded when the Director answers it: the Director's Decide writes its picks
  (`SymphonyElixir.DirectorMoves`) through `record/3`, and Record a decision on a ticket's page
  writes the Director's ruling, which no Question asked for, the same way
  (`SymphonyElixir.DirectorRulings`, keyed `ruling-director-<id>`). Nothing reads a Linear comment for a
  decision: a reply under a request, or a plain comment opening with `Decision:` or `Ruling:`,
  answers nothing. A ruling recorded before (keyed `ruling-<comment id>`) stays on the record, and a
  later entry with the same answer is skipped. The agents' comment tools still refuse a body that
  reads as a ruling (`ruling?/1`, `SymphonyElixir.AgentTools.Linear`), so no agent writes one.
  `stored/2` reads a ticket's decisions from the store, and `prompt_section/1` renders them for the
  implementation, reviewer and QA prompts, with no Linear read.

  A decision records no event of its own: the answer is its Question's `question.answered`
  (`SymphonyElixir.Questions`). The `decision.*` events a ticket recorded before stay in its history
  (`SymphonyElixir.TicketEvents.Types`).

  Older tickets may still carry a Decisions section Symphony once wrote into their Linear
  description, between `<!-- symphony:decisions:start -->` and `<!-- symphony:decisions:end -->`.
  It is left as it is: a description write carries it through untouched (`start_marker/0`,
  `end_marker/0`), and `strip/1` keeps it out of prompts and out of the ask. It is never read for a
  decision.
  """

  require Logger

  alias SymphonyElixir.{Config, PathUnlock, PromptSafety, RunStore, TicketState}

  @start_marker "<!-- symphony:decisions:start -->"
  @end_marker "<!-- symphony:decisions:end -->"
  @identifier_pattern ~r/\b[A-Z][A-Z0-9]*-\d+\b/
  @defer_pattern ~r/\bdefer\w*\b/i
  @out_of_scope_pattern ~r/\b(defer\w*|out of scope|not in scope|leave (it|them|that) (out|for))\b/i
  @in_scope_pattern ~r/\bin scope\b/i
  # A negation up to two words before a phrase: `do not defer`, `no need to defer`.
  @negation_pattern ~r/\b(not|never|no|cannot|\w+n['’]t)\s+(\w+\s+){0,2}$/iu
  @answer_max_length 600
  # A plain comment a person opens with `Decision:` or `Ruling:`, bold or not.
  @ruling_pattern ~r/\A\s*(?:\*\*|__)?(?:decision|ruling)\s*(?:\*\*|__)?\s*:\s*(?:\*\*|__)?\s*(\S.*)\z/isu
  @ruling_prefix "ruling-"
  @prompt_limit 10_000

  @typedoc """
  One recorded decision. `key` is the id of the request comment it answers; `unlocks`, when the
  answer picked an option that unlocks protected paths, names them.
  """
  @type entry :: %{
          optional(:unlocks) => [String.t()],
          key: String.t(),
          date: Date.t(),
          title: String.t(),
          question: String.t(),
          answer: String.t(),
          scope: String.t()
        }

  @typedoc "A decision read back from the store, with its `D<n>` label."
  @type recorded :: %{
          optional(:unlocks) => [String.t()],
          id: String.t(),
          key: String.t(),
          date: Date.t() | String.t(),
          title: String.t(),
          question: String.t(),
          answer: String.t(),
          scope: String.t()
        }

  @doc "The marker that opens the Decisions section an older description may still carry."
  @spec start_marker() :: String.t()
  def start_marker, do: @start_marker

  @doc "The marker that closes the Decisions section an older description may still carry."
  @spec end_marker() :: String.t()
  def end_marker, do: @end_marker

  @doc """
  Builds an entry from what a person decided: the request comment's id, the day, the request's
  title and question, and the answer. Text is folded onto one line and loses comment markers, so
  it cannot close the section early. The scope is read from the answer (`scope/1`). `unlocks` are
  the protected paths the picked option unlocks; only paths on the protected list are kept.
  """
  @spec entry(String.t(), Date.t(), String.t() | nil, String.t() | nil, String.t(), [String.t()]) :: entry()
  def entry(key, %Date{} = date, title, question, answer, unlocks \\ []) do
    answer = answer |> one_line() |> String.slice(0, @answer_max_length)
    title = one_line(title || question || "")

    %{key: key, date: date, title: title, question: one_line(question || title), answer: answer, scope: scope(answer)}
    |> put_unlocks(PathUnlock.protected(unlocks))
  end

  defp put_unlocks(entry, []), do: entry
  defp put_unlocks(entry, unlocks), do: Map.put(entry, :unlocks, unlocks)

  @doc """
  What an answer means for the ticket's scope: `Deferred to TP-x` when it defers the work to a
  named ticket, `Out of scope` when it keeps the work out of this ticket, `In scope` when it says
  so, else `As answered`. A phrase with a negation just before it (`do not defer`) counts for
  nothing, so an answer that rejects a deferral is never recorded as one.
  """
  @spec scope(String.t()) :: String.t()
  def scope(answer) when is_binary(answer) do
    case deferred_to(answer) do
      nil -> unnamed_scope(answer)
      identifier -> "Deferred to #{identifier}"
    end
  end

  defp unnamed_scope(answer) do
    cond do
      affirmed(@out_of_scope_pattern, answer) != [] -> "Out of scope"
      affirmed(@in_scope_pattern, answer) != [] -> "In scope"
      true -> "As answered"
    end
  end

  # The ticket named after the first deferral the answer does not negate.
  defp deferred_to(answer) do
    Enum.find_value(affirmed(@defer_pattern, answer), fn {start, length} ->
      rest = binary_part(answer, start + length, byte_size(answer) - start - length)

      case Regex.run(@identifier_pattern, rest) do
        [identifier] -> identifier
        nil -> nil
      end
    end)
  end

  # Where `pattern` matches `answer` without a negation just before it, as `{start, length}`.
  defp affirmed(pattern, answer) do
    pattern
    |> Regex.scan(answer, return: :index)
    |> Enum.map(&hd/1)
    |> Enum.reject(fn {start, _length} -> Regex.match?(@negation_pattern, binary_part(answer, 0, start)) end)
  end

  # The entries whose request has no entry yet, each once. A ruling is also left out when the
  # record, or a ruling before it, already records its answer.
  defp missing(entries, keys, recorded) do
    keys = MapSet.new(keys)
    answers = MapSet.new(recorded, &normalize(&1.answer))

    entries
    |> Enum.reject(&MapSet.member?(keys, &1.key))
    |> Enum.uniq_by(& &1.key)
    |> Enum.reject(&(ruling_key?(&1.key) and MapSet.member?(answers, normalize(&1.answer))))
    |> Enum.uniq_by(&if(ruling_key?(&1.key), do: {:ruling, normalize(&1.answer)}, else: {:request, &1.key}))
  end

  defp ruling_key?(key), do: String.starts_with?(key, @ruling_prefix)

  @doc """
  The recorded decision a new request with this title or question would ask again, if any: a title
  or question that matches one already decided, ignoring case and spacing.
  """
  @spec find([recorded() | entry()], String.t() | nil, String.t() | nil) :: recorded() | entry() | nil
  def find(decisions, title, question) do
    asked = [title, question] |> Enum.filter(&is_binary/1) |> Enum.map(&normalize/1) |> Enum.reject(&(&1 == ""))
    Enum.find(decisions, fn decision -> Enum.any?([decision.title, decision.question], &(normalize(&1) in asked)) end)
  end

  # Linear escapes markdown in the text it stores, so a backslash counts for nothing.
  defp normalize(text), do: text |> String.replace("\\", "") |> one_line() |> String.downcase()

  @doc """
  The description without the Decisions section an older description may still carry, nil staying
  nil: an old section is never read for a decision, and never reaches a prompt or the ask.
  """
  @spec strip(String.t() | nil) :: String.t() | nil
  def strip(description) when is_binary(description) do
    case split(description) do
      {:block, before, _block, rest} ->
        [String.trim_trailing(before), String.trim_leading(rest)] |> Enum.reject(&(&1 == "")) |> Enum.join("\n\n")

      _none_or_unterminated ->
        description
    end
  end

  def strip(description), do: description

  @doc """
  The recorded decisions as a prompt reads them (`stored/2`): a heading and the decisions wrapped as
  untrusted Linear text, or an empty string when there are none.
  """
  @spec prompt_section([recorded()]) :: String.t()
  def prompt_section(decisions) when is_list(decisions) do
    case decisions do
      [] ->
        ""

      decisions ->
        text = Enum.map_join(decisions, "\n", &"#{&1.id}: #{&1.question} Answer: #{&1.answer} Scope: #{&1.scope}.")

        """
        Recorded decisions (a person's answers to this ticket's decision requests and the rulings they gave in comments; they are part of its scope):
        #{PromptSafety.linear_block(text, "linear_issue_decisions", @prompt_limit)}
        """
    end
  end

  @doc """
  Whether `body` is a person's ruling: a comment that opens with `Decision:` or `Ruling:` (any
  case, bold or not) and says something after it.
  """
  @spec ruling?(String.t() | term()) :: boolean()
  def ruling?(body) when is_binary(body), do: Regex.match?(@ruling_pattern, body)
  def ruling?(_body), do: false

  @doc """
  The decisions recorded on `issue` (a map with its `:id`), read from its store record in the order
  they were recorded and labelled `D1`, `D2`… None when the store can't be read. `opts[:store]`
  overrides the store.
  """
  @spec stored(map(), keyword()) :: [recorded()]
  def stored(issue, opts \\ []) when is_map(issue) do
    with issue_id when is_binary(issue_id) <- Map.get(issue, :id),
         {:ok, decisions} <- read_decisions(Keyword.get(opts, :store, RunStore), issue_id) do
      label(decisions)
    else
      _unavailable -> []
    end
  end

  defp label(decisions), do: decisions |> Enum.with_index(1) |> Enum.map(fn {decision, index} -> Map.put(decision, :id, "D#{index}") end)

  @doc """
  Records `entries` on the issue's store record: the ones it lacks go into it, and nothing else is
  written; the ticket's Linear description is left as it is. `opts[:repo_key]` names the ticket's
  repo (else the configured one), and `opts[:store]` overrides the store.
  """
  @spec record(String.t(), [entry()], keyword()) :: :ok | {:error, term()}
  def record(issue_id, entries, opts) when is_binary(issue_id) and is_list(entries) do
    result =
      with {:ok, repo_key} <- repo_key(opts),
           do: store_decisions(repo_key, issue_id, entries, opts)

    case logged(issue_id, result) do
      {:ok, _decisions} -> :ok
      error -> error
    end
  end

  defp logged(issue_id, {:error, reason} = error) do
    Logger.warning("Failed to record decisions on issue_id=#{issue_id}: #{inspect(reason)}")
    error
  end

  defp logged(_issue_id, result), do: result

  defp repo_key(opts) do
    case Keyword.get(opts, :repo_key) || Config.repo_key_or_nil() do
      repo_key when is_binary(repo_key) and repo_key != "" -> {:ok, repo_key}
      _none -> {:error, :missing_repo_key}
    end
  end

  # The record's decisions once `entries` are in it; the store is written only when that adds a
  # decision.
  defp store_decisions(repo_key, issue_id, entries, opts) do
    store = Keyword.get(opts, :store, RunStore)

    with {:ok, stored} <- read_decisions(store, issue_id) do
      case missing(entries, Enum.map(stored, & &1.key), stored) do
        [] -> {:ok, stored}
        new -> store.record_ticket_decisions(repo_key, issue_id, new)
      end
    end
  end

  defp read_decisions(store, issue_id) do
    case store.get_ticket_state(issue_id) do
      {:error, _reason} = error -> error
      record -> {:ok, TicketState.decisions(record)}
    end
  end

  # `block` runs from the start marker through the end marker; `before` and `rest` are the bytes
  # around it, untouched.
  defp split(description) do
    case :binary.split(description, @start_marker) do
      [_description] ->
        :none

      [before, after_start] ->
        case :binary.split(after_start, @end_marker) do
          [_unterminated] -> {:unterminated, before}
          [inner, rest] -> {:block, before, @start_marker <> inner <> @end_marker, rest}
        end
    end
  end

  defp one_line(text) when is_binary(text) do
    text
    |> String.replace(["<!--", "-->"], "")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.trim_leading("#")
    |> String.trim()
  end
end
