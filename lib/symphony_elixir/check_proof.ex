defmodule SymphonyElixir.CheckProof do
  @moduledoc """
  Whether a recorded proof of a plan's check (`SymphonyElixir.TicketChecks`) still holds: a check
  proved `by: test` or `by: attached` is a claim of the run that recorded it, and it counts only
  while what it rests on is still there. A proved `removed` check
  (`SymphonyElixir.CheckType`) rests on its search, whoever recorded the proof.

  A proof by a test names one test or several (`tests`: each a `file` and, unless the whole file
  proves the check, a `name`), and it holds when each of them does. A proof recorded with a `test`
  alone (every one from before 2026-12-26) names that one, the path of its file first
  (`test/x_test.exs: the test`, `test/x_test.exs:12`): `tests/1` reads both. `test_fault/2` is the
  one judge of such a proof, with the same words when a run records it
  (`SymphonyElixir.AgentTools.TicketLedger`, and the runner of a run on a host before it sends it)
  and at the `plan_checks` step.

  `claims/2` reads what each such proof rests on (`rests_on`), from the ticket's whole ledger:

    * `%{test: file, tests: tests}`: the tests a `by: test` proof names, and the first one's file;
    * `%{file: path}`: the repository file a `by: attached` proof names as its `evidence`;
    * `%{search: text}`: the text a `removed` check searches the repository for;
    * `%{unproved: reason}`: a proof that rests on nothing Symphony can look at, one that names no
      test or a test with no file (`test_not_found`) or an attachment that names neither an event of the ticket
      nor a file (`nothing_attached`).

  A `by: attached` proof whose `evidence` is an event of the ticket rests on what Symphony keeps, so
  it is no claim and always holds.

  `unproved/4` judges the claims against the checkout and gives the ones that do not hold, each with
  why (`unproved`: a `reason` of `reasons/0` and a `text`):

    * a proof by a test counts while the checkout holds each file and test it names (`test_fault`
      says what is missing), else `test_not_found`. That the test is there is the proof: whether
      a run or GitHub ran it, passed it or skipped it is never asked. A test that fails comes back as
      any failure does, from the step that runs it or from the pull request's red check;
    * a repository file counts while the checkout holds it (`file?`), else `attachment_removed`;
    * a search counts while it finds nothing in the checkout (`searched` says why it does not:
      `SymphonyElixir.CheckSearch.fault/2`), else `found_again`.

  Nothing is read from what an agent wrote in prose: the ledger's proofs and the checkout are the
  only sources.
  """

  alias SymphonyElixir.CodeSpan
  alias SymphonyElixir.TicketChecks

  @reasons ~w(test_not_found attachment_removed nothing_attached found_again)
  @claimed_by ["test", "attached"]
  @test_file ~r{^\s*((?:[\w.@+-]+/)*[\w.@+-]+\.\w+)(?::\d+)*(?::?\s|$)}u

  # The longest `test` an event holds.
  @test_max 500
  @accepted "Name each test in `tests`, by its `file` and its `name` as the file writes it."

  @typedoc "A test a proof names: its file and its name (nil for the whole file), or, in a proof with a `test` alone, that text."
  @type named_test :: %{file: String.t(), name: String.t() | nil} | String.t()

  @typedoc "What a test a proof names lacks in the checkout, nil when it is there."
  @type test_finder :: (named_test() -> String.t() | nil)

  @typedoc "A proved check with what its proof rests on (`rests_on`)."
  @type claim :: map()

  @typedoc "What says why a claim does not hold, nil when it does."
  @type fault_finder :: (claim() -> String.t() | nil)

  @doc "The reasons a proof does not hold, as a `check.reopened` records them."
  @spec reasons() :: [String.t()]
  def reasons, do: @reasons

  @doc """
  The checks of `checks` (`SymphonyElixir.TicketChecks.list/1`) proved by a test, by an
  attachment that names no event of the ticket (`events`, the whole ledger) or, for a `removed`
  check, by its search, each with what its proof rests on (see the moduledoc).
  """
  @spec claims([TicketChecks.check()], [map()]) :: [claim()]
  def claims(checks, events) when is_list(checks) and is_list(events) do
    ids = MapSet.new(events, & &1.id)

    for %{state: :proved, proved_by: %{by: by} = proof} = check <- checks,
        rests_on = claim(check, by, proof, ids),
        do: Map.put(check, :rests_on, rests_on)
  end

  defp claim(%{type: "removed", search: search}, _by, _proof, _ids), do: %{search: search}
  defp claim(_check, by, proof, ids) when by in @claimed_by, do: rests_on(by, proof, ids)
  defp claim(_check, _by, _proof, _ids), do: nil

  defp rests_on("test", proof, _ids) do
    case tests(proof) do
      [first | _rest] = tests -> if no_file(tests) == [], do: %{test: file(first), tests: tests}, else: %{unproved: "test_not_found"}
      [] -> %{unproved: "test_not_found"}
    end
  end

  defp rests_on("attached", proof, ids) do
    evidence = proof.evidence |> to_string() |> String.trim()

    cond do
      evidence == "" -> %{unproved: "nothing_attached"}
      MapSet.member?(ids, evidence) -> nil
      repository_path?(evidence) -> %{file: evidence}
      true -> %{unproved: "nothing_attached"}
    end
  end

  defp repository_path?(path), do: Path.type(path) == :relative and ".." not in Path.split(path) and not String.contains?(path, ["\n", "\0"])

  @doc """
  The tests `proof` names (a `check.proved` payload, a walkthrough step's `proof`, or a check's
  `proved_by`): its `tests`, else its `test` alone. A file loses its `./`, and a name written over
  several lines reads as one line. An entry that names no file is left out.
  """
  @spec tests(map()) :: [named_test()]
  def tests(proof) when is_map(proof) do
    case field(proof, :tests) do
      [_ | _] = tests -> for test <- tests, named = structured(test), do: named
      _none -> proof |> field(:test) |> single()
    end
  end

  defp structured(%{} = test) do
    with file when is_binary(file) <- field(test, :file), file when file != "" <- String.trim(file) do
      %{file: String.replace_prefix(file, "./", ""), name: test |> field(:name) |> single() |> List.first()}
    else
      _no_file -> nil
    end
  end

  defp structured(_test), do: nil

  defp single(test) when is_binary(test), do: test |> String.replace(~r/\s*\R\s*/u, " ") |> String.trim() |> List.wrap() |> Enum.reject(&(&1 == ""))
  defp single(_none), do: []

  # A payload validated on write has atom keys; an agent's arguments and a stored record may have strings.
  defp field(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  @doc "The tests `proof` names as one text (`<file>: <name>; <file>`), for a person or a prompt to read; nil when it names none."
  @spec text(map()) :: String.t() | nil
  def text(proof) when is_map(proof) do
    case tests(proof) do
      [] -> nil
      tests -> Enum.map_join(tests, "; ", &test_text/1)
    end
  end

  defp test_text(%{file: file, name: nil}), do: file
  defp test_text(%{file: file, name: name}), do: "#{file}: #{name}"
  defp test_text(test), do: test

  @doc """
  The validated `proof` as its event keeps it: its `tests` as `tests/1` reads them, and the first of
  them as `test`, which is all a build from before `tests` reads and holds by itself.
  """
  @spec recorded(map()) :: map()
  def recorded(proof) when is_map(proof) do
    case tests(proof) do
      [%{} = first | _rest] = tests -> Map.merge(proof, %{tests: Enum.map(tests, &kept/1), test: first_test(first)})
      [test] -> proof |> Map.delete(:tests) |> Map.put(:test, test)
      [] -> Map.drop(proof, [:test, :tests])
    end
  end

  defp kept(%{file: file, name: nil}), do: %{file: file}
  defp kept(test), do: test

  # A text too long for `test` leaves the file, which is a proof by itself.
  defp first_test(test) do
    text = test_text(test)
    if String.length(text) > @test_max, do: test.file, else: text
  end

  @doc """
  Why a proof that names `tests` does not hold, or nil when it does: it names none, one of them has no
  file, or the checkout lacks one (`missing_test`), each such test said. With `file: :optional` a
  test may be named with no file, as a walkthrough step's may.
  """
  @spec test_fault([named_test()], test_finder(), keyword()) :: String.t() | nil
  def test_fault(tests, missing_test, opts \\ []) when is_list(tests) and is_function(missing_test, 1) do
    no_file = if Keyword.get(opts, :file) == :optional, do: [], else: no_file(tests)

    cond do
      tests == [] -> not_found("the proof names no test")
      no_file != [] -> not_found("the proof names no test file (#{Enum.map_join(no_file, ", ", &quoted/1)})")
      true -> tests |> Enum.map(missing_test) |> Enum.reject(&is_nil/1) |> lacking()
    end
  end

  defp lacking([]), do: nil
  defp lacking(missing), do: missing |> Enum.join("; ") |> not_found()

  defp not_found(why), do: "test not found: #{why}. #{@accepted}"

  defp no_file(tests), do: Enum.filter(tests, &is_nil(file(&1)))

  defp file(%{file: file}), do: file
  defp file(test), do: test_file(test)

  @doc "The test file a proof's `test` names: the path it opens with, without a `:line`; nil when it opens with none."
  @spec test_file(String.t() | nil) :: String.t() | nil
  def test_file(test) when is_binary(test) do
    case Regex.run(@test_file, test, capture: :all_but_first) do
      [file] -> String.trim_leading(file, "./")
      nil -> nil
    end
  end

  def test_file(_test), do: nil

  @doc "The test's own name in a proof's `test`: what follows its file (`test_file/1`); empty when nothing does."
  @spec test_name(String.t()) :: String.t()
  def test_name(test) when is_binary(test) do
    [_file, named] = String.split(test, test_file(test) || "", parts: 2)
    named |> String.replace(~r/^(?::\d+)*[:›\s]*/u, "") |> String.trim()
  end

  @doc """
  The claims of `claims` that do not hold, each with why (`unproved`: `reason` and `text`), judged
  against the checkout: `file?` says whether it holds a path, `searched` says why a `removed`
  check's search does not prove it (nil when its text is gone), and `test_fault` why a proof by a
  test does not hold (`test_fault/3`; nil when it does). See the moduledoc.
  """
  @spec unproved([claim()], (String.t() -> boolean()), fault_finder(), fault_finder()) :: [claim()]
  def unproved(claims, file?, searched, test_fault)
      when is_list(claims) and is_function(file?, 1) and is_function(searched, 1) and is_function(test_fault, 1) do
    for %{rests_on: rests_on} = claim <- claims,
        {reason, text} <- List.wrap(fault(rests_on, claim, {file?, searched, test_fault})),
        do: Map.put(claim, :unproved, %{reason: reason, text: text})
  end

  defp fault(%{search: _text}, claim, {_file?, searched, _test_fault}) do
    with text when is_binary(text) <- searched.(claim), do: {"found_again", text}
  end

  defp fault(%{unproved: "test_not_found"}, claim, _checkout),
    do: {"test_not_found", claim.proved_by |> tests() |> test_fault(fn _test -> nil end)}

  defp fault(%{unproved: "nothing_attached"}, _claim, _checkout),
    do: {"nothing_attached", "nothing is attached: the proof names neither an `evidence` event of this ticket nor a file of the repository."}

  defp fault(%{file: path}, _claim, {file?, _searched, _test_fault}) do
    if not file?.(path), do: {"attachment_removed", "the attached file `#{path}` is not on the branch any more."}
  end

  defp fault(%{test: _file}, claim, {_file?, _searched, test_fault}) do
    with text when is_binary(text) <- test_fault.(claim), do: {"test_not_found", text}
  end

  defp quoted(text), do: text |> String.slice(0, 120) |> CodeSpan.of()
end
