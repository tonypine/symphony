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
  `findings`, `window_tests`, `failed_check`, `plan_checks`).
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
            repeat: nil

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
          repeat: String.t() | nil
        }
end
