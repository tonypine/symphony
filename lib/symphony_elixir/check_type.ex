defmodule SymphonyElixir.CheckType do
  @moduledoc """
  The types a check of a ticket's plan (`SymphonyElixir.TicketPlan`) is written in. A type fixes
  how the check is proved and by whom, inside the ticket's own runs:

    * `test`: behaviour in code. A test of the pull request proves it; the coding run names the
      test, and the proof counts while Symphony ran that test and it passed
      (`SymphonyElixir.CheckProof`).
    * `qa_step`: something a person judges at an interface of the product. QA walks it on the built
      app: the check gives the `action` and what to `expect`, and where it is walked.
    * `design_match`: a screen matches its design. QA compares the two.
    * `removed`: something is gone from the repository. The check gives the text to `search` for
      (and optionally the `path` to search under), and Symphony itself runs the search at the
      plan's checks step (`SymphonyElixir.CheckSearch`): it proves the check when the search finds
      nothing.

  A stored check also holds how it is proved as a `proof` (`proof/1`), which is what the handoff
  gate, the QA split and the merge guard read.

  A plan written before checks had types holds only a `kind` and a `proof`. Its type is derived
  when the plan is read (`typed/1`): `proof: test` is `test`, `proof: design` is `design_match`,
  `proof: qa` or `kind: qa` is `qa_step`. A stored check that derives to none of the types (one
  proved by something `attached`, or by the pull request's CI) is not a check: it is left out of
  the plan when the plan is read, so nothing lists it, waits on it or asks anyone about it.
  """

  @proofs %{"test" => "test", "qa_step" => "qa", "design_match" => "design", "removed" => "search"}
  @types Map.keys(@proofs)

  @doc "The types a plan's check is written in."
  @spec types() :: [String.t()]
  def types, do: @types

  @doc "How a check of `type` is proved, as a stored check's `proof` says it."
  @spec proof(String.t()) :: String.t()
  def proof(type) when type in @types, do: Map.fetch!(@proofs, type)

  @doc "The stored `check` with its `type`: the one it holds, else the one its `kind` and `proof` derive to. Nil when no type fits: it is not a check."
  @spec typed(map()) :: map() | nil
  def typed(%{} = check) do
    case field(check, :type) || derived(field(check, :kind), field(check, :proof)) do
      nil -> nil
      type -> Map.put(check, :type, type)
    end
  end

  defp derived(_kind, "test"), do: "test"
  defp derived(_kind, "design"), do: "design_match"
  defp derived(_kind, "qa"), do: "qa_step"
  defp derived("qa", _proof), do: "qa_step"
  defp derived(_kind, _proof), do: nil

  @doc "The type of `check`, in the word a run, the Conductor and a person read: the one it holds, else the one its `kind` and `proof` derive to."
  @spec of(map()) :: String.t() | nil
  def of(%{} = check), do: field(check, :type) || derived(field(check, :kind), field(check, :proof))

  @doc "Whether QA walks `check` as a step: a `qa_step`, or a `qa` check of a plan written before types."
  @spec walked?(map()) :: boolean()
  def walked?(%{} = check), do: field(check, :type) == "qa_step" or field(check, :kind) == "qa"

  @doc "Whether `check` may say where it is walked or drawn (`setting`, `walked_on`): one QA walks, or a `design_match`."
  @spec placed?(map()) :: boolean()
  def placed?(%{} = check), do: walked?(check) or field(check, :type) == "design_match"

  # A check validated on write has atom keys; one a caller hands to a write may still have strings.
  defp field(check, key), do: Map.get(check, key, Map.get(check, Atom.to_string(key)))
end
