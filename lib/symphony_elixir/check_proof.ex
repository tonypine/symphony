defmodule SymphonyElixir.CheckProof do
  @moduledoc """
  Whether a recorded proof of a plan's check (`SymphonyElixir.TicketChecks`) still holds: a check
  proved `by: test` or `by: attached` is a claim of the run that recorded it, and it counts only
  while what it rests on is something Symphony itself saw. A proved `removed` check
  (`SymphonyElixir.CheckType`) rests on its search, whoever recorded the proof.

  `claims/2` reads what each such proof rests on (`rests_on`), from the ticket's whole ledger:

    * `%{test: file}`: the test file a `by: test` proof names, the path its `test` opens with
      (`test/x_test.exs: the test`, `test/x_test.exs:12`);
    * `%{file: path}`: the repository file a `by: attached` proof names as its `evidence`;
    * `%{search: text}`: the text a `removed` check searches the repository for;
    * `%{unproved: reason}`: a proof that rests on nothing Symphony can look at, a `test` that
      names no file (`test_not_found`) or an attachment that names neither an event of the ticket
      nor a file (`nothing_attached`).

  A `by: attached` proof whose `evidence` is an event of the ticket rests on what Symphony keeps, so
  it is no claim and always holds.

  `unproved/3` judges the claims against the test runs Symphony saw and the checkout, and gives the
  ones that do not hold, each with why (`unproved`: a `reason` of `reasons/0` and a `text`):

    * a test counts when the checkout holds it (`missing_test` says what is missing, else
      `test_not_found`) and the newest run that was given its file passed and did not skip it. The
      runs are Symphony's own: a test step of the step list (`step.completed` of a machine step,
      with its `test_files` and `tests_skipped`) and a call of the `run_tests` tool (`tests.ran`,
      with its `files`, `failed_files`, `files_without_result` and `skipped`; one of single tests names no `files` and proves
      nothing, since a test may pass alone and fail beside its file's others). A run that failed the file is `failed`; one
      that skipped or excluded the test is `skipped`: the one the proof names, or every test of its
      file, when the run names the tests it left out (`tests_not_run`), else any test, since a skip
      in the run cannot be told then from the test the proof names; a file no
      run was given is `never_ran`, with the reason of the step list's changed-tests step when the
      repository's manifest leaves it empty;
    * a repository file counts while the checkout holds it (`file?`), else `attachment_removed`;
    * a search counts while it finds nothing in the checkout (`searched` says why it does not:
      `SymphonyElixir.CheckSearch.fault/2`), else `found_again`.

  Nothing is read from what an agent wrote in prose: the events and the checkout are the only
  sources.
  """

  alias SymphonyElixir.TicketChecks

  @reasons ~w(skipped never_ran failed test_not_found attachment_removed nothing_attached found_again)
  @claimed_by ["test", "attached"]
  @test_file ~r{^\s*((?:[\w.@+-]+/)*[\w.@+-]+\.\w+)(?::\d+)*(?::?\s|$)}u
  @changed_tests_step "tests_changed"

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
    case test_file(proof.test) do
      nil -> %{unproved: "test_not_found"}
      file -> %{test: file}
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
  against the ticket's `events` (oldest first) and the checkout: `file?` says whether it holds a
  path, and `searched` says why a `removed` check's search does not prove it (nil when its text
  is gone), and `missing_test` what the checkout does not hold of the test a proof names (nil when
  it holds it). See the moduledoc.
  """
  @spec unproved([claim()], [map()], (String.t() -> boolean()), fault_finder(), fault_finder()) :: [claim()]
  def unproved(claims, events, file?, searched \\ fn _claim -> nil end, missing_test \\ fn _claim -> nil end)
      when is_list(claims) and is_list(events) and is_function(file?, 1) and is_function(searched, 1) do
    runs = Enum.flat_map(events, &test_run/1)
    empty = empty_reason(events)

    for %{rests_on: rests_on} = claim <- claims,
        {reason, text} <- List.wrap(fault(rests_on, claim, runs, empty, {file?, searched, missing_test})),
        do: Map.put(claim, :unproved, %{reason: reason, text: text})
  end

  defp fault(%{search: _text}, claim, _runs, _empty, {_file?, searched, _missing_test}) do
    with text when is_binary(text) <- searched.(claim), do: {"found_again", text}
  end

  defp fault(%{unproved: "test_not_found"}, claim, _runs, _empty, _file?),
    do: {"test_not_found", "test not found: the proof names no test file (#{quoted(claim.proved_by.test)}). Name it as `<test file>: <test name>`."}

  defp fault(%{unproved: "nothing_attached"}, _claim, _runs, _empty, _file?),
    do: {"nothing_attached", "nothing is attached: the proof names neither an `evidence` event of this ticket nor a file of the repository."}

  defp fault(%{file: path}, _claim, _runs, _empty, {file?, _searched, _missing_test}) do
    if file?.(path), do: nil, else: {"attachment_removed", "the attached file `#{path}` is not on the branch any more."}
  end

  defp fault(%{test: file}, claim, runs, empty, {_file?, _searched, missing_test}) do
    case missing_test.(claim) do
      nil -> run_fault(file, claim, runs, empty)
      missing -> {"test_not_found", "test not found: #{missing}."}
    end
  end

  defp run_fault(file, claim, runs, empty) do
    case runs |> Enum.filter(&(file in &1.files)) |> List.last() do
      nil -> {"never_ran", never_ran(file, empty)}
      run -> if(file in run.without_result, do: {"never_ran", no_result(file, run)}, else: ended_fault(file, claim, run))
    end
  end

  defp ended_fault(file, claim, run) do
    case run do
      %{failed: failed} = run when failed != [] ->
        if(file in failed, do: {"failed", "failed: #{run.by} failed `#{file}`."}, else: skipped(file, claim, run))

      %{coverage_gap: [_ | _]} = run ->
        {"failed", "failed: every test passed in #{run.by} that ran `#{file}`, and its coverage check of what changed failed. Cover what it names and run `#{file}` again."}

      run ->
        skipped(file, claim, run)
    end
  end

  defp skipped(_file, _claim, %{skipped: 0}), do: nil

  defp skipped(file, claim, %{not_run: not_run} = run) when is_list(not_run) do
    if Enum.any?(not_run, &left_out?(&1, file, claim.proved_by.test)),
      do: {"skipped", "skipped: #{run.by} skipped #{quoted(claim.proved_by.test)}, and a skipped test proves nothing. Give it what it needs to run."}
  end

  defp skipped(file, _claim, run),
    do:
      {"skipped",
       "skipped: #{run.by} that ran `#{file}` skipped #{run.skipped} test(s), and a skipped test proves nothing. " <>
         "Give the tests what they need, or run `#{file}` alone with your tool that runs tests when the skipped tests are another file's."}

  # Whether the test a proof names (`<file>: <name>`, `<file>:<line>`) is one a run left out: that
  # test, or any of a file it left out whole.
  defp left_out?(not_run, file, test) do
    line = field(not_run, :line)
    name = field(not_run, :name)
    [_file, named] = String.split(test, Path.basename(file), parts: 2)
    said = named |> String.replace(~r/^[:›\s\d]+/u, "") |> String.trim() |> String.trim("\"") |> String.replace(~r/^test\s+/, "")

    field(not_run, :file) == file and
      (name == nil or Regex.match?(~r/^:#{line}\b/, named) or (said != "" and (name == said or String.ends_with?(name, " " <> said))))
  end

  defp no_result(file, run),
    do:
      "never ran: #{run.by}, the last to take `#{file}`, got no result for it (its command timed out, did not start, or ended before it is known to have reached it). Run it with your tool that runs tests."

  defp never_ran(file, nil), do: "never ran: no test step of Symphony and no test run of an agent's ran `#{file}`. Run it with your tool that runs tests."
  defp never_ran(file, reason), do: "never ran: #{reason}, so Symphony ran no test of `#{file}`."

  # A test run Symphony saw: the files it was given, the ones that failed and how many tests it
  # skipped. A machine step's is only Symphony's to record; `tests.ran` is the `run_tests` tool's.
  defp test_run(%{type: "tests.ran", payload: payload}) do
    case field(payload, :files) do
      [_ | _] = files -> [run("the agent's test run", files, payload, :skipped)]
      _none -> []
    end
  end

  defp test_run(%{type: "step.completed", payload: payload}) do
    case {field(payload, :mode), field(payload, :test_files)} do
      {"machine", [_ | _] = files} -> [run("the step `#{field(payload, :step_id)}`", files, payload, :tests_skipped)]
      _other -> []
    end
  end

  defp test_run(_event), do: []

  defp run(by, files, payload, skipped),
    do: %{
      by: by,
      files: files,
      failed: field(payload, :failed_files) || [],
      without_result: field(payload, :files_without_result) || [],
      coverage_gap: field(payload, :coverage_gap) || [],
      skipped: field(payload, skipped) || 0,
      not_run: field(payload, :tests_not_run)
    }

  # Why the step list's changed-tests step ran nothing, when its newest end says the manifest
  # leaves it empty.
  defp empty_reason(events) do
    events
    |> Enum.filter(&(&1.type == "step.completed" and field(&1.payload, :mode) == "machine" and field(&1.payload, :step_id) == @changed_tests_step))
    |> List.last()
    |> case do
      %{payload: payload} -> if field(payload, :outcome) == "empty", do: field(payload, :reason)
      nil -> nil
    end
  end

  defp quoted(text), do: "`" <> (text |> to_string() |> String.slice(0, 120)) <> "`"

  # A payload validated on write has atom keys; a stored or reported one may have kept strings.
  defp field(payload, key), do: Map.get(payload, key, Map.get(payload, Atom.to_string(key)))
end
