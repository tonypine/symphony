defmodule SymphonyElixir.StepList.Step do
  @moduledoc """
  One step of the central step list (`SymphonyElixir.StepList`): its `id` (what `on_fail` names),
  `title`, `mode` (`machine`, `orchestrated` or `delegated`, as `SymphonyElixir.TicketEvents.Types`
  says), how long it may run (`timeout_ms`), the step a failure returns to (`on_fail`; none ends the
  run), how many times in a row it may end with no result before the run pauses on a Question
  (`no_result_limit`), and for an agent step what its turn runs with (`model`, `effort`,
  `session`, `repeat`), its `prompt` and its `answer`, as a step of `phases.qa`
  (`SymphonyElixir.Config.Schema.Phases.Step`) has them.

  A machine step carries no command: it is bound to a box of the repository's manifest (`box`:
  `:fast` for the code loop's fast format and lint checks, `:types` for the types checks with the
  slow format and lint checks, `:generated`, `:tests`, `:wider`)
  and, for the tests, to a tier (`tier`, `SymphonyElixir.TestRunner.tier/0`), and runs the
  manifest's commands for it. A machine step with no box is one of Symphony's own (`prepare`,
  `findings`, `e2e_tests`, `failed_check`, `plan_checks`). One with a `skip_reason` never runs in the
  run kind's list: it keeps its place there and ends skipped, saying why.
  """

  @enforce_keys [:id, :title, :mode]
  defstruct id: nil,
            title: nil,
            mode: nil,
            box: nil,
            tier: nil,
            prompt: nil,
            answer: %{},
            timeout_ms: nil,
            on_fail: nil,
            no_result_limit: 2,
            model: nil,
            effort: nil,
            session: nil,
            repeat: nil,
            skip_reason: nil

  @typedoc "A box of the manifest a machine step runs: `:fast` is the fast format and lint entries, `:types` the types box with the slow ones."
  @type box :: :fast | :types | :generated | :tests | :wider

  @type t :: %__MODULE__{
          id: String.t(),
          title: String.t(),
          mode: String.t(),
          box: box() | nil,
          tier: SymphonyElixir.TestRunner.tier() | nil,
          prompt: String.t() | nil,
          answer: %{optional(String.t()) => String.t()},
          timeout_ms: pos_integer() | nil,
          on_fail: String.t() | nil,
          no_result_limit: pos_integer(),
          model: String.t() | nil,
          effort: String.t() | nil,
          session: String.t() | nil,
          repeat: String.t() | nil,
          skip_reason: String.t() | nil
        }

  @boxes Map.new(~w(fast types generated tests wider)a, &{Atom.to_string(&1), &1})
  @tiers Map.new(~w(last_failures changed related wider)a, &{Atom.to_string(&1), &1})
  @fields Map.new(~w(id title mode prompt answer timeout_ms on_fail no_result_limit model effort session repeat skip_reason)a, &{Atom.to_string(&1), &1})

  @doc """
  The step `encoded` names, as a run spec carries it (`SymphonyElixir.RemoteRuns.RunSpec`): string
  keys, the box and tier as strings. A box or tier the list does not know is refused.
  """
  @spec decode(map()) :: {:ok, t()} | {:error, {:invalid_step, term()}}
  def decode(%{"id" => id, "title" => title, "mode" => mode} = encoded) when is_binary(id) and is_binary(title) and is_binary(mode) do
    with {:ok, box} <- known_atom(encoded["box"], @boxes),
         {:ok, tier} <- known_atom(encoded["tier"], @tiers) do
      fields = for {key, value} <- encoded, field = @fields[key], field != nil, do: {field, value}
      {:ok, struct(__MODULE__, fields ++ [box: box, tier: tier])}
    end
  end

  def decode(encoded), do: {:error, {:invalid_step, encoded}}

  defp known_atom(nil, _known), do: {:ok, nil}

  defp known_atom(value, known) do
    case Map.fetch(known, value) do
      {:ok, atom} -> {:ok, atom}
      :error -> {:error, {:invalid_step, value}}
    end
  end
end
