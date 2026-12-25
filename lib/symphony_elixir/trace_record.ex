defmodule SymphonyElixir.TraceRecord do
  @moduledoc """
  One trace: what a fresh reviewer found when it followed a change's path from end to end. The
  Grooming loop's traces (`plan.traced`) and a code review's (`verdict.recorded`'s `trace`) have
  this one shape.

    * `segments`: the path in order, from what feeds the change to who sees the result. Each has an
      `id`, its `name`, `where` it runs (a repository, a host, an external service), whether it
      `exists` (`yes`, `partly` or `no`), the `evidence`, its `owner` (a plan check, a sub-ticket
      key, `none needed`, or nil when it needs one and has none) and what it is `tested_by`. It may name
      the `files` of the ticket's repository its evidence rests on, when it rests on nothing else.
    * `gaps`: what is missing. Each has an `id` Symphony gives (`g1`, `g2`, on), the `segment` it is
      on, what is `missing`, what it `would_cause`, a `suggested_fix`, its `severity` (`major` or
      `minor`) and `needs_director`, true when only the Director can settle it.
    * `earlier`: the gaps of earlier traces that were still open, each marked `closed`, `partly` or
      `open`, with the `proof`. An entry carries the gap's own fields too.

  A major gap would stall a run or send it back, leave a segment nobody owns, build on a contract
  nobody decided, or leave the asked result unproved. `parse/2` adds Symphony's own rule: a segment
  that does not exist, or only partly, and that the reviewer found nobody to own is a major gap,
  whatever the reviewer called it. One the reviewer says needs no owner (`none needed`) is none: a
  limit of the plan covers it, or it is the pipeline's own, which Symphony watches.

  Nothing of a trace is cut: a string longer than its field holds, or a longer list, refuses the
  trace with why. A string that only explains (the evidence, the proof) may be left out, which reads
  as what could not be read.
  """

  @exists ~w(yes partly no)
  @severities ~w(major minor)
  @marks ~w(closed partly open)
  @max_segments 60
  @max_gaps 40
  @max_files 60
  # Far over what a real trace holds.
  @id 200
  @short 1_000
  @long 5_000
  @no_owner ~r/\A\s*(|-|none|null|nobody|no one|no owner|unowned|unknown)\s*\.?\s*\z/i

  @unread "The reviewer could not read it."
  # A field is how long its text may be, with what it reads as when it is left out, for one that may be.
  @segment_texts [id: @id, name: @short, where: @short, evidence: {@long, @unread}]
  @gap_texts [segment: @id, missing: @long, would_cause: @long, suggested_fix: @long]
  @gap_fields [:segment, :missing, :would_cause, :suggested_fix, :severity, :needs_director]

  @earlier_schema %{
    "type" => "array",
    "description" => "One entry per earlier gap you were given, by its id. Empty when you were given none.",
    "items" => %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["id", "state", "proof"],
      "properties" => %{
        "id" => %{"type" => "string", "description" => "The earlier gap's id, e.g. g2."},
        "state" => %{"type" => "string", "enum" => @marks, "description" => "closed, partly (some of it is left) or open."},
        "proof" => %{"type" => "string", "description" => "What you read that shows it."}
      }
    }
  }

  @schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["segments", "gaps"],
    "properties" => %{
      "segments" => %{
        "type" => "array",
        "minItems" => 1,
        "maxItems" => @max_segments,
        "description" => "The path, in order: what feeds the change, each place it runs, who sees the result.",
        "items" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["id", "name", "where", "exists", "evidence", "owner", "tested_by"],
          "properties" => %{
            "id" => %{"type" => "string", "description" => "p1, p2, and on, in the order of the path."},
            "name" => %{"type" => "string", "description" => "The segment in a few plain words."},
            "where" => %{"type" => "string", "description" => "The repository, host or external service it lives in."},
            "exists" => %{"type" => "string", "enum" => @exists, "description" => "Whether it exists today."},
            "evidence" => %{"type" => "string", "description" => "What you read that shows it: a file and line, or the fact you were given."},
            "owner" => %{
              "type" => ["string", "null"],
              "description" =>
                "Who makes it: a plan check's id, a sub-ticket's key, or `none needed` for a segment that exists, or that this work does not have to make. null when it needs one and has none."
            },
            "tested_by" => %{"type" => ["string", "null"], "description" => "How it is proved, today or by the plan. null when nothing proves it."}
          }
        }
      },
      "gaps" => %{
        "type" => "array",
        "maxItems" => @max_gaps,
        "description" => "What is missing. Empty when nothing is.",
        "items" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["segment", "missing", "would_cause", "suggested_fix", "severity", "needs_director"],
          "properties" => %{
            "segment" => %{"type" => "string", "description" => "The id of the segment it is on."},
            "missing" => %{"type" => "string", "description" => "What is missing, in plain words."},
            "would_cause" => %{"type" => "string", "description" => "What goes wrong if nobody adds it."},
            "suggested_fix" => %{"type" => "string", "description" => "The smallest change that closes it."},
            "severity" => %{"type" => "string", "enum" => @severities},
            "needs_director" => %{
              "type" => "boolean",
              "description" =>
                "True only when nobody but the person can settle it: a choice of theirs the ask leaves open, or something only they have. False when the code, the facts or ordinary judgement settle it."
            }
          }
        }
      },
      "earlier" => @earlier_schema
    }
  }

  @event_gap [
    segment: {:string, @id},
    missing: {:string, @long},
    would_cause: {:string, @long},
    suggested_fix: {:string, @long},
    severity: {:enum, @severities},
    needs_director: :boolean
  ]
  @event_fields [
    segments:
      {:list,
       {:map,
        [
          id: {:string, @id},
          name: {:string, @short},
          where: {:string, @short},
          exists: {:enum, @exists},
          evidence: {:string, @long},
          owner: {:optional, {:string, @short}},
          tested_by: {:optional, {:string, @short}},
          files: {:optional, {:list, {:string, @short}, @max_files}}
        ]}, @max_segments},
    gaps: {:list, {:map, [id: {:string, 20}] ++ @event_gap}, @max_gaps + @max_segments},
    earlier:
      {:list,
       {:map,
        [id: {:string, @id}, state: {:enum, @marks}, proof: {:string, @long}] ++
          for({name, spec} <- @event_gap, do: {name, {:optional, spec}})}}
  ]

  @typedoc "A part of the path the change lives on."
  @type segment :: %{
          optional(:files) => [String.t()],
          id: String.t(),
          name: String.t(),
          where: String.t(),
          exists: String.t(),
          evidence: String.t(),
          owner: String.t() | nil,
          tested_by: String.t() | nil
        }

  @typedoc "What is missing on a segment."
  @type gap :: %{
          id: String.t(),
          segment: String.t(),
          missing: String.t(),
          would_cause: String.t(),
          suggested_fix: String.t(),
          severity: String.t(),
          needs_director: boolean()
        }

  @typedoc "An earlier gap as a trace marked it, with the fields of the gap it marks when they were given."
  @type earlier_gap :: %{
          required(:id) => String.t(),
          required(:state) => String.t(),
          required(:proof) => String.t(),
          optional(atom()) => String.t() | boolean()
        }

  @type trace :: %{segments: [segment()], gaps: [gap()], earlier: [earlier_gap()]}

  @doc "The JSON schema of a trace, as a model answers it."
  @spec schema() :: map()
  def schema, do: @schema

  @doc "The JSON schema of a trace's `earlier` alone, for a turn that only marks the gaps it is given."
  @spec earlier_schema() :: map()
  def earlier_schema do
    %{"type" => "object", "additionalProperties" => false, "required" => ["earlier"], "properties" => %{"earlier" => @earlier_schema}}
  end

  @doc "A trace's fields as `SymphonyElixir.TicketEvents.Types` specs, for the events that hold one."
  @spec event_fields() :: keyword()
  def event_fields, do: @event_fields

  @doc "`parse/2` of a trace with no earlier gaps."
  @spec parse(term()) :: {:ok, trace()} | {:error, String.t()}
  def parse(answer), do: parse(answer, [])

  @doc """
  Reads a decoded trace (its keys strings or atoms): `{:ok, trace}` with atom keys, or
  `{:error, why}`, a sentence the model can act on. `opts`:

    * `earlier`: the open gaps of earlier traces (`t:gap/0`). Each is in the trace's `earlier`, with
      its own fields; one the answer does not mark stays `open`, and an entry that marks none of
      them is left out. Without it, `earlier` holds what the answer marked.
    * `first_gap`: the number of the first gap's id (1 by default), for a caller that keeps gap ids
      unique over several traces.
    * `earlier_segments`: the segments of an earlier trace of the same path. An entry of `segments` with
      `"stands": true` is that trace's segment, as it was read then, with the fields the entry gives beside
      its `id` in place of that one's, so a re-trace writes only the ones it read again. One no earlier
      segment has is refused, and so is one marked `read_again`.
  """
  @spec parse(term(), keyword()) :: {:ok, trace()} | {:error, String.t()}
  def parse(answer, opts) when is_map(answer) and not is_struct(answer) do
    standing = Map.new(Keyword.get(opts, :earlier_segments, []), &{field(&1, :id), &1})

    with {:ok, segments} <- entries(answer, :segments, &segment(&1, standing)),
         :ok <- some_segments(segments),
         {:ok, gaps} <- entries(answer, :gaps, &gap/1),
         {:ok, earlier} <- parse_earlier(answer, Keyword.get(opts, :earlier)) do
      {:ok, %{segments: segments, gaps: identified(gaps ++ unowned(segments, gaps), Keyword.get(opts, :first_gap, 1)), earlier: earlier}}
    end
  end

  def parse(_answer, _opts), do: {:error, "a trace must be a JSON object"}

  @doc """
  Reads the `earlier` of a decoded answer against the `gaps` it was asked to mark, as `parse/2`
  does with its `earlier` option. Nil `gaps` keep what the answer marked.
  """
  @spec parse_earlier(term(), [map()] | nil) :: {:ok, [earlier_gap()]} | {:error, String.t()}
  def parse_earlier(answer, gaps) when is_map(answer) do
    with {:ok, marks} <- entries(answer, :earlier, &mark/1) do
      {:ok, if(is_nil(gaps), do: marks, else: Enum.map(gaps, &marked(&1, marks)))}
    end
  end

  def parse_earlier(_answer, _gaps), do: {:error, "the answer must be a JSON object"}

  @doc "The major gaps a trace found itself."
  @spec majors(map()) :: [map()]
  def majors(trace), do: for(gap <- field(trace, :gaps) || [], field(gap, :severity) == "major", do: gap)

  @doc "The major gaps a trace leaves open: its own, and every earlier one it marked `partly` or `open`."
  @spec open_majors(map()) :: [map()]
  def open_majors(trace) do
    majors(trace) ++ for(gap <- field(trace, :earlier) || [], field(gap, :state) != "closed", do: gap)
  end

  # ── Reading an answer ────────────────────────────────────────────────

  defp entries(answer, name, read) do
    case field(answer, name) do
      nil -> {:ok, []}
      entries when is_list(entries) -> collect(entries, name, read)
      _other -> {:error, "`#{name}` must be a list"}
    end
  end

  defp collect(entries, name, read) do
    if length(entries) > most(name),
      do: {:error, "`#{name}` lists #{length(entries)} entries, and it may list at most #{most(name)}"},
      else: read_each(entries, name, read)
  end

  defp read_each(entries, name, read) do
    read_entries = Enum.map(entries, &if(is_map(&1), do: read.(&1), else: {:error, "must be an object"}))

    case List.keyfind(read_entries, :error, 0) do
      nil -> {:ok, Enum.map(read_entries, &elem(&1, 1))}
      {:error, why} -> {:error, "an entry of `#{name}` #{why}"}
    end
  end

  defp most(:segments), do: @max_segments
  defp most(:gaps), do: @max_gaps
  defp most(:earlier), do: @max_gaps + @max_segments

  defp some_segments([]), do: {:error, "`segments` must hold at least one entry"}
  defp some_segments(_segments), do: :ok

  defp segment(entry, standing) do
    id = field(entry, :id)

    case {field(entry, :stands), standing} do
      {true, %{^id => %{"read_again" => true}}} -> {:error, "says that #{inspect(id)} `stands`, and that one is to be read again"}
      {true, %{^id => earlier}} -> earlier |> by_name() |> Map.merge(by_name(entry)) |> segment()
      {true, _none} -> {:error, "says that #{inspect(id)} `stands`, and no earlier segment has that id"}
      _read_again -> segment(entry)
    end
  end

  defp by_name(entry), do: Map.new(entry, fn {name, value} -> {to_string(name), value} end)

  defp segment(entry) do
    with {:ok, texts} <- texts(entry, @segment_texts),
         {:ok, exists} <- choice(entry, :exists, @exists),
         {:ok, owner} <- text(entry, :owner, @short),
         {:ok, tested_by} <- text(entry, :tested_by, @short) do
      {:ok, texts |> Map.merge(%{exists: exists, owner: owner, tested_by: tested_by}) |> Map.merge(files(entry))}
    end
  end

  # The files only save a later trace its reading: a list Symphony cannot take is no list.
  defp files(entry) do
    with [_ | _] = files when length(files) <= @max_files <- field(entry, :files),
         true <- Enum.all?(files, &(is_binary(&1) and String.trim(&1) != "" and String.length(&1) <= @short)) do
      %{files: files}
    else
      _none -> %{}
    end
  end

  defp gap(entry) do
    with {:ok, texts} <- texts(entry, @gap_texts),
         {:ok, severity} <- choice(entry, :severity, @severities) do
      {:ok, Map.merge(texts, %{severity: severity, needs_director: field(entry, :needs_director) == true})}
    end
  end

  defp mark(entry) do
    with {:ok, texts} <- texts(entry, id: @id, proof: {@long, @unread}),
         {:ok, state} <- choice(entry, :state, @marks) do
      {:ok, Map.put(texts, :state, state)}
    end
  end

  # An earlier gap with what the answer says of it; one the answer says nothing of is open.
  defp marked(gap, marks) do
    id = field(gap, :id)
    mark = Enum.find(marks, %{id: id, state: "open", proof: "The trace did not say."}, &(&1.id == id))
    for(name <- @gap_fields, value = field(gap, name), into: %{}, do: {name, value}) |> Map.merge(mark)
  end

  # Symphony's own rule: a segment that is not there, that needs making and that nobody makes is a major gap.
  defp unowned(segments, gaps) do
    held = for gap <- gaps, gap.severity == "major", do: gap.segment

    for %{exists: exists, owner: owner} = segment <- segments, exists != "yes", no_owner?(owner), segment.id not in held do
      %{
        segment: segment.id,
        missing: "#{segment.name} #{if exists == "no", do: "does not exist", else: "exists only in part"}, and nothing in the plan makes it.",
        would_cause: "The work reaches this part of the path and cannot go on.",
        suggested_fix: "Say in the plan who makes it: the work of this ticket, or a sub-ticket. If it can only be seen after the delivery, state that in the plan's limits.",
        severity: "major",
        needs_director: false
      }
    end
  end

  defp no_owner?(nil), do: true
  defp no_owner?(owner), do: Regex.match?(@no_owner, owner)

  defp identified(gaps, first), do: for({gap, number} <- Enum.with_index(gaps, first), do: Map.put(gap, :id, "g#{number}"))

  defp texts(entry, fields) do
    Enum.reduce_while(fields, {:ok, %{}}, fn {name, field}, {:ok, texts} ->
      {max, left_out} = if is_tuple(field), do: field, else: {field, nil}

      case text(entry, name, max) do
        {:ok, nil} when is_nil(left_out) -> {:halt, {:error, "needs a non-empty `#{name}`"}}
        {:ok, text} -> {:cont, {:ok, Map.put(texts, name, text || left_out)}}
        {:error, _why} = refused -> {:halt, refused}
      end
    end)
  end

  # The text a field holds, nil for none.
  defp text(entry, name, max) do
    text = with text when is_binary(text) <- field(entry, name), do: String.trim(text)

    cond do
      not is_binary(text) or text == "" -> {:ok, nil}
      String.length(text) > max -> {:error, "holds #{String.length(text)} characters in `#{name}`, which may hold at most #{max}"}
      true -> {:ok, text}
    end
  end

  defp choice(entry, name, choices) do
    value = field(entry, name)
    if value in choices, do: {:ok, value}, else: {:error, "needs `#{name}` to be one of #{Enum.join(choices, ", ")}"}
  end

  defp field(map, name), do: Map.get(map, name, Map.get(map, Atom.to_string(name)))
end
