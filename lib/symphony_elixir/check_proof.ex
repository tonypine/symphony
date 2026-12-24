defmodule SymphonyElixir.CheckProof do
  @moduledoc """
  Whether a recorded proof of a plan's check (`SymphonyElixir.TicketChecks`) still holds: a check
  proved `by: test` or `by: attached` is a claim of the run that recorded it, and it counts only
  while what it rests on is still there. A proved `removed` check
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

  `unproved/4` judges the claims against the checkout and gives the ones that do not hold, each with
  why (`unproved`: a `reason` of `reasons/0` and a `text`):

    * a test counts while the checkout holds its file and the test the proof names (`missing_test`
      says what is missing), else `test_not_found`. That the test is there is the proof: whether
      a run or GitHub ran it, passed it or skipped it is never asked. A test that fails comes back as
      any failure does, from the step that runs it or from the pull request's red check;
    * a repository file counts while the checkout holds it (`file?`), else `attachment_removed`;
    * a search counts while it finds nothing in the checkout (`searched` says why it does not:
      `SymphonyElixir.CheckSearch.fault/2`), else `found_again`.

  Nothing is read from what an agent wrote in prose: the ledger's proofs and the checkout are the
  only sources.
  """

  alias SymphonyElixir.TicketChecks

  @reasons ~w(test_not_found attachment_removed nothing_attached found_again)
  @claimed_by ["test", "attached"]
  @test_file ~r{^\s*((?:[\w.@+-]+/)*[\w.@+-]+\.\w+)(?::\d+)*(?::?\s|$)}u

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
  against the checkout: `file?` says whether it holds a path, `searched` says why a `removed`
  check's search does not prove it (nil when its text is gone), and `missing_test` what the checkout
  does not hold of the test a proof names (nil when it holds it). See the moduledoc.
  """
  @spec unproved([claim()], (String.t() -> boolean()), fault_finder(), fault_finder()) :: [claim()]
  def unproved(claims, file?, searched, missing_test)
      when is_list(claims) and is_function(file?, 1) and is_function(searched, 1) and is_function(missing_test, 1) do
    for %{rests_on: rests_on} = claim <- claims,
        {reason, text} <- List.wrap(fault(rests_on, claim, {file?, searched, missing_test})),
        do: Map.put(claim, :unproved, %{reason: reason, text: text})
  end

  defp fault(%{search: _text}, claim, {_file?, searched, _missing_test}) do
    with text when is_binary(text) <- searched.(claim), do: {"found_again", text}
  end

  defp fault(%{unproved: "test_not_found"}, claim, _checkout),
    do: {"test_not_found", "test not found: the proof names no test file (#{quoted(claim.proved_by.test)}). Name it as `<test file>: <test name>`."}

  defp fault(%{unproved: "nothing_attached"}, _claim, _checkout),
    do: {"nothing_attached", "nothing is attached: the proof names neither an `evidence` event of this ticket nor a file of the repository."}

  defp fault(%{file: path}, _claim, {file?, _searched, _missing_test}) do
    if not file?.(path), do: {"attachment_removed", "the attached file `#{path}` is not on the branch any more."}
  end

  defp fault(%{test: _file}, claim, {_file?, _searched, missing_test}) do
    with missing when is_binary(missing) <- missing_test.(claim), do: {"test_not_found", "test not found: #{missing}."}
  end

  defp quoted(text), do: "`" <> (text |> to_string() |> String.slice(0, 120)) <> "`"
end
