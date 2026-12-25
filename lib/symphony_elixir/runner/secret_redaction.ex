defmodule SymphonyElixir.Runner.SecretRedaction do
  @moduledoc """
  Keeps the values of a run's secrets out of what leaves the runner for Symphony. An app, a check or an
  agent may print a secret the run was given, and what it printed is quoted in files, transcripts,
  reasons and questions. Rather than each of those remembering it, every request to Symphony's Run API
  is redacted whole as it is sent (`redact_request/1`, `SymphonyElixir.Runner.RunApiClient`). The
  runner's own copies, in its sandbox, keep what was printed.

  The run's values are held for the runner's whole life (`hold/1`), and none in Symphony itself, where
  every function here changes nothing but `redact_file/3`, which is given the values.

    * A text is redacted wherever it stands in a request, but under the keys of identifiers (`exempt?/1`).
      Those Symphony matches with what it holds (a step, a check, a file, an enum), and a value that is a
      common word (`password`) would change them. The exempt keys are named rather than the free ones: a
      key no one named is then redacted, and forgetting one breaks an identifier where all see it, and
      never lets a secret out.
    * A text cut before it is sent could end in half a value, which no one would find. So a text is cut
      with `first_characters/2`, `last_characters/2` and `last_bytes/2`, which never cut inside one. A cut
      made another way, by a tool that shortened its own output among them, is met as the text is sent:
      a start or an end of a value is taken out too, where the text ends or an ellipsis marks a cut. One
      under 16 bytes stays: the parts of a database's address are ordinary words.
    * What stands in a value's place is never longer than it, so a text within its limit stays within it.
    * Only a text file can have a value taken out: another length breaks any other file. One that holds a
      value is refused where it is kept (`check_file/1`), and a request that carries one all the same
      carries why in its place.

  A value is found without the blanks around it, as it is or as JSON writes it inside a string (twice
  over, for a transcript that quotes a JSON file), and each line of a value of several lines on its own.
  A value, or a line of one, under 6 bytes is not looked for: a word as short as `true` is in any text
  (`too_short/2` names those secrets, which the ticket is told). Nor is a value found that was encoded or
  drawn in a picture, or one inside a compressed file.
  """

  @redacted "[redacted]"
  @shortest 6
  @in_work "holds the value of one of the run's secrets, which saved work does not keep: taking it out would change the work"
  @not_text "it holds the value of one of the run's secrets, which cannot be taken out of a file that is not text"

  # Where a text was cut: at its ends, and beside these, whatever blanks or brackets stand between.
  @cut_marks ["…", "..."]
  @beside_cut [" ", "\n", "\r", "\t", "[", "]"]
  @shortest_piece 16

  # The keys of identifiers that do not end as one (`exempt?/1`): the enums of the events a runner or its
  # agent records, then the names of steps, files, tests, commits and tools Symphony matches.
  @enum_keys ~w(by class ended_because environment event holds kind mode outcome severity state status tag type verdict)
  @name_keys ~w(adapter at base branch catalogs checks extension failed_files failed_tests failed_then_skipped file files files_without_result found_again head image missing_files
                missing_tests model effort part parent path paths platform product pushed_head recorded_head returns_to runtime scenario
                secrets service session sha since start_head test test_files tests tests_without_result tool types unlocks waives workspace_state)

  # -- the run's values ------------------------------------------------------------

  @doc "Holds `values` (`values/2`) as the run's, for the life of the runner."
  @spec hold([String.t()]) :: :ok
  def hold(values), do: :persistent_term.put(__MODULE__, values)

  defp held, do: :persistent_term.get(__MODULE__, [])

  @doc "The texts to take out: every form of the values `read_secret` holds for `names`."
  @spec values([String.t()], (String.t() -> String.t() | nil)) :: [String.t()]
  def values(names, read_secret) do
    for name <- names, value = trimmed(read_secret.(name)), text <- [value | String.split(value, ["\r\n", "\n"])], form <- forms(String.trim(text)), uniq: true, do: form
  end

  @doc "The secrets of `names` whose value is too short to be taken out of a text."
  @spec too_short([String.t()], (String.t() -> String.t() | nil)) :: [String.t()]
  def too_short(names, read_secret) do
    short? = fn value -> value not in [nil, ""] and byte_size(value) < @shortest end
    for name <- names, short?.(trimmed(read_secret.(name))), uniq: true, do: name
  end

  defp trimmed(nil), do: nil
  defp trimmed(value), do: String.trim(value)

  defp forms(text) when byte_size(text) < @shortest, do: []
  defp forms(text), do: [text, in_json(text), text |> in_json() |> in_json()]

  defp in_json(value) do
    case Jason.encode(value) do
      {:ok, quoted} -> binary_part(quoted, 1, byte_size(quoted) - 2)
      {:error, _no_text} -> value
    end
  end

  # -- what is sent ----------------------------------------------------------------

  @doc """
  The `body` of a request to Symphony, as JSON, without the run's secrets: its texts, the artifact of each of
  its `reports` and the files a tool attaches (`artifact_files`).
  """
  @spec redact_request(map()) :: map()
  def redact_request(body) do
    case held() do
      [] -> body
      values -> body |> Jason.encode!() |> Jason.decode!() |> redact_value(values)
    end
  end

  defp redact_value(%{"artifact" => artifact, "artifact_meta" => %{} = meta} = report, values) when is_binary(artifact) do
    {artifact, meta} = redact_artifact(artifact, meta, values)
    report |> Map.drop(["artifact", "artifact_meta"]) |> redact_fields(values) |> Map.merge(%{"artifact" => artifact, "artifact_meta" => redact_fields(meta, values)})
  end

  defp redact_value(%{"name" => name, "bytes" => bytes} = file, values) when is_binary(bytes) and map_size(file) == 2 do
    {bytes, _meta} = redact_artifact(bytes, %{}, values)
    %{"name" => name, "bytes" => bytes}
  end

  # A test a run left out, which `run_tests` matches by its file and its name (`tests_not_run`).
  defp redact_value(%{"file" => _file, "name" => name} = test, values), do: test |> Map.delete("name") |> redact_fields(values) |> Map.put("name", name)

  defp redact_value(text, values) when is_binary(text), do: redact(text, values)
  defp redact_value(list, values) when is_list(list), do: Enum.map(list, &redact_value(&1, values))
  defp redact_value(%{} = map, values), do: redact_fields(map, values)
  defp redact_value(other, _values), do: other

  defp redact_fields(map, values) do
    Map.new(map, fn {key, value} -> {key, if(exempt?(key), do: redact_below(value, values), else: redact_value(value, values))} end)
  end

  # An identifier, or a list of them, as it is; what a map under such a key holds is judged by its own keys.
  defp redact_below(%{} = map, values), do: redact_value(map, values)
  defp redact_below(list, values) when is_list(list), do: Enum.map(list, &redact_below(&1, values))
  defp redact_below(identifier, _values), do: identifier

  @doc "Whether `key` holds an identifier, which Symphony matches and is sent as it is."
  @spec exempt?(String.t()) :: boolean()
  def exempt?(key), do: key in ["id", "ids"] or String.ends_with?(key, ["_id", "_ids"]) or key in @enum_keys or key in @name_keys

  # A transcript is JSON lines, each with keys of its own.
  defp redact_artifact(encoded, meta, values) do
    bytes = Base.decode64!(encoded)

    cond do
      not text?(bytes) and not holds?(bytes, values) -> {encoded, meta}
      not text?(bytes) -> {Base.encode64("This file is not here: #{@not_text}.\n"), Map.merge(meta, %{"kind" => "file", "extension" => ".txt"})}
      meta["kind"] == "transcript" -> {bytes |> String.split("\n") |> Enum.map_join("\n", &redact_line(&1, values)) |> Base.encode64(), meta}
      true -> {bytes |> redact(values) |> Base.encode64(), meta}
    end
  end

  defp redact_line(line, values) do
    case Jason.decode(line) do
      {:ok, %{} = entry} -> entry |> redact_value(values) |> Jason.encode!()
      _no_entry -> redact(line, values)
    end
  end

  @doc """
  A file's `bytes` without the run's secrets, for a file Symphony keeps (a ticket's saved session and notes): a
  transcript (`:transcript`, JSON lines) entry by entry, as a report's transcript is, any other text (`:text`) as it
  stands. A file that is not text and holds one is refused, with why.
  """
  @spec redact_file(binary(), :transcript | :text) :: {:ok, binary()} | {:error, String.t()}
  def redact_file(bytes, kind), do: redact_file(bytes, kind, held())

  @doc "`redact_file/2` with `values` (`values/2`), for a file the run that sent it held no secrets to redact by."
  @spec redact_file(binary(), :transcript | :text, [String.t()]) :: {:ok, binary()} | {:error, String.t()}
  def redact_file(bytes, kind, values) do
    cond do
      not holds?(bytes, values) -> {:ok, bytes}
      not text?(bytes) -> {:error, @not_text}
      kind == :transcript -> {:ok, bytes |> String.split("\n") |> Enum.map_join("\n", &redact_line(&1, values))}
      true -> {:ok, redact(bytes, values)}
    end
  end

  @doc """
  Why a piece of a ticket's work (`bytes`: a change, a file) cannot be kept by Symphony: it holds one of the run's
  secrets, which taking out would change the work put back.
  """
  @spec check_work(binary()) :: :ok | {:error, String.t()}
  def check_work(bytes), do: if(holds?(bytes, held()), do: {:error, @in_work}, else: :ok)

  @doc "Why a file's `bytes` cannot go to Symphony: they hold one of the run's secrets, and are not text."
  @spec check_file(binary()) :: :ok | {:error, String.t()}
  def check_file(bytes), do: if(holds?(bytes, held()) and not text?(bytes), do: {:error, @not_text}, else: :ok)

  # A PDF may be plain text throughout, with the place of each of its parts written in it.
  defp text?(bytes), do: String.valid?(bytes) and :binary.match(bytes, <<0>>) == :nomatch and not String.starts_with?(bytes, "%PDF-")

  # -- cutting a text --------------------------------------------------------------

  @doc "The first `most` characters of `text`, or fewer when one of the run's secrets stands across the cut."
  @spec first_characters(String.t(), non_neg_integer()) :: String.t()
  def first_characters(text, most) do
    kept = String.slice(text, 0, most)
    {start, _finish} = around(text, byte_size(kept))
    binary_part(text, 0, start)
  end

  @doc "The last `most` characters of `text`, or fewer when one of the run's secrets stands across the cut."
  @spec last_characters(String.t(), non_neg_integer()) :: String.t()
  def last_characters(text, most), do: last_bytes(text, text |> String.slice(-min(most, String.length(text)), most) |> byte_size())

  @doc "The last `most` bytes of `text`, or fewer when one of the run's secrets stands across the cut."
  @spec last_bytes(binary(), non_neg_integer()) :: binary()
  def last_bytes(text, most) do
    size = byte_size(text)
    {_start, finish} = around(text, max(size - most, 0))
    binary_part(text, finish, size - finish)
  end

  # The value that stands across the byte `cut` of `text`, from where to where; the cut itself when none does.
  defp around(text, cut) do
    text
    |> whole_values(held())
    |> Enum.find_value({cut, cut}, fn {start, length} ->
      if start < cut and cut < start + length, do: {start, start + length}
    end)
  end

  # -- taking values out -----------------------------------------------------------

  @doc "`text` with each of `values` replaced: all are looked for in the text as it came, and what several cover goes as one."
  @spec redact(binary(), [String.t()]) :: binary()
  def redact(text, values) do
    case spans(text, values) do
      [] -> text
      spans -> replaced(spans, text)
    end
  end

  defp spans(_text, []), do: []
  defp spans(text, values), do: (whole_values(text, values) ++ cut_values(text, values)) |> Enum.sort() |> merged()

  defp whole_values(text, values) do
    if holds?(text, values), do: values |> Enum.flat_map(&:binary.matches(text, &1)) |> Enum.sort() |> merged(), else: []
  end

  # The starts of values that end at a cut, and the ends of those that start at one, of @shortest_piece bytes or more.
  defp cut_values(text, values) do
    size = byte_size(text)
    marks = :binary.matches(text, @cut_marks)
    ends = [size | Enum.map(marks, &elem(&1, 0))] |> Enum.map(&before_blanks(text, &1)) |> Enum.uniq()
    starts = [0 | Enum.map(marks, fn {at, length} -> at + length end)] |> Enum.map(&after_blanks(text, &1)) |> Enum.uniq()

    values
    |> Enum.filter(&(byte_size(&1) > @shortest_piece))
    |> Enum.flat_map(&(values_started(text, &1, ends) ++ values_ended(text, &1, starts)))
  end

  defp before_blanks(text, at), do: if(at > 0 and binary_part(text, at - 1, 1) in @beside_cut, do: before_blanks(text, at - 1), else: at)
  defp after_blanks(text, at), do: if(at < byte_size(text) and binary_part(text, at, 1) in @beside_cut, do: after_blanks(text, at + 1), else: at)

  defp values_started(text, value, ends) do
    opening = binary_part(value, 0, @shortest_piece)
    ends = MapSet.new(ends)

    for {start, _length} <- :binary.matches(text, opening), shared = :binary.longest_common_prefix([rest(text, start), value]), MapSet.member?(ends, start + shared), do: {start, shared}
  end

  defp values_ended(text, value, starts) do
    closing = binary_part(value, byte_size(value) - @shortest_piece, @shortest_piece)
    starts = MapSet.new(starts)

    for {at, length} <- :binary.matches(text, closing),
        finish = at + length,
        shared = :binary.longest_common_suffix([binary_part(text, 0, finish), value]),
        MapSet.member?(starts, finish - shared),
        do: {finish - shared, shared}
  end

  defp rest(text, start), do: binary_part(text, start, byte_size(text) - start)

  defp holds?(_text, []), do: false
  defp holds?(text, values), do: :binary.match(text, values) != :nomatch

  defp merged([{start, length}, {next, next_length} | rest]) when next <= start + length, do: merged([{start, max(length, next + next_length - start)} | rest])
  defp merged([span | rest]), do: [span | merged(rest)]
  defp merged([]), do: []

  defp replaced(spans, text) do
    {pieces, from} =
      Enum.map_reduce(spans, 0, fn {start, length}, from ->
        marker = String.slice(@redacted, 0, text |> binary_part(start, length) |> String.length())
        {[binary_part(text, from, start - from), marker], start + length}
      end)

    IO.iodata_to_binary([pieces, binary_part(text, from, byte_size(text) - from)])
  end
end
