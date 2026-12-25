defmodule SymphonyElixir.PhaseSteps.StepSink do
  @moduledoc """
  Where the step walker (`SymphonyElixir.PhaseSteps`) writes what it records and reads what it needs
  of earlier steps. The walker runs in two places: on the Mac (`SymphonyElixir.PhaseSteps.LocalSink`,
  the ticket's own ledger and artifact store) and inside a remote runner, which has no ledger and
  buffers its reports for the Run API. The context's `:sink` is the module that does it.
  """

  alias SymphonyElixir.WaiverRequests

  @typedoc "What a kept artifact is: its `kind`, its `label` and the file `extension` of its bytes."
  @type artifact_meta :: %{kind: String.t(), label: String.t(), extension: String.t()}

  @typedoc "What an event carries besides its payload: the `artifacts` it kept and the `head_sha` it passed on."
  @type event_opt :: {:artifacts, [String.t()]} | {:head_sha, String.t() | nil}

  @doc "Records a ticket event of `type` with `payload`, with the artifacts it kept (`keep_artifact/3`) and head on it."
  @callback record_event(context :: map(), type :: String.t(), payload :: map(), opts :: [event_opt()]) :: :ok

  @doc "Keeps `bytes` as an artifact; the ids it kept (none when it could not)."
  @callback keep_artifact(context :: map(), bytes :: binary(), meta :: artifact_meta()) :: [String.t()]

  @doc """
  All the ticket's events, as the walker reads them (it filters what it needs): `step.started` and
  `step.completed` to skip a step that already passed, to run the failed tests first and to go on
  where a run stopped, the phase marks around them, and the findings QA recorded.
  """
  @callback step_events(context :: map()) :: [map()]

  @doc "All the ticket's events like `step_events/1`, but an error when the ledger cannot be read, which the findings step reports."
  @callback read_ticket_events(context :: map()) :: {:ok, [map()]} | {:error, term()}

  @doc """
  The version of the ticket's plan its checks are read from now, nil when it has none or Symphony
  cannot be reached. Read before the checks, so a version written in between is never named for them.
  """
  @callback plan_version(context :: map()) :: non_neg_integer() | nil

  @doc "The open checks of the ticket's plan the coding work proves: by a test, by Symphony's search, or by an attachment."
  @callback unproved_checks(context :: map()) :: [map()]

  @doc """
  The proved checks of the plan whose proof is a run's claim, by a test or an attached file, each
  with what it rests on (`SymphonyElixir.TicketJourney.proof_claims/1`).
  """
  @callback proof_claims(context :: map()) :: [map()]

  @doc """
  Records the `removed` checks of `checks` as proved by Symphony's search of the run's checkout,
  which found nothing (`SymphonyElixir.CheckSearch`).
  """
  @callback prove_searched(context :: map(), checks :: [map()]) :: :ok

  @doc """
  Records that the run met `checks` nobody can prove, and answers what to do: `:retry` the first
  time, `:ask` the person when the run before it met the same.
  """
  @callback refuse_checks(context :: map(), checks :: [map()]) :: :retry | :ask

  @doc """
  The run's requests to waive open checks of the plan (`SymphonyElixir.WaiverRequests.list/2`), each
  by its `check_id`, with the Conductor's words once it refused one (`refusal`, else nil).
  """
  @callback waiver_requests(context :: map()) :: [
              %{:check_id => String.t(), :refusal => String.t() | nil, optional(atom()) => term()}
            ]

  @doc """
  Waits for the Conductor's answers to the run's requests to waive `check_ids`: the ones it refused,
  with its words, and the ones it did not answer (`t:SymphonyElixir.WaiverRequests.answers/0`).
  """
  @callback await_waiver_answers(context :: map(), check_ids :: [String.t()]) ::
              {:ok, WaiverRequests.answers()} | {:error, term()}

  @doc """
  The last `step.completed` the agent recorded for `step_id` in the run since `since`, or nil when
  it recorded none.
  """
  @callback find_agent_completion(context :: map(), step_id :: String.t(), since :: DateTime.t()) :: map() | nil

  @doc "Puts the artifacts `artifact_ids` on `event`, an event `find_agent_completion/3` answered."
  @callback attach_artifacts(context :: map(), event :: map(), artifact_ids :: [String.t()]) :: :ok | {:error, term()}

  @doc "The run `run_id` when a restart interrupted it in the phase the ticket is in now, else nil."
  @callback find_interrupted_run(context :: map(), run_id :: String.t()) :: map() | nil

  @doc "The bytes of a kept artifact, or an error when it is gone."
  @callback read_artifact(context :: map(), artifact_id :: String.t()) :: {:ok, binary()} | {:error, term()}

  @doc """
  Asks the person `request` (a decision request, `SymphonyElixir.DecisionRequest.check/1`) at the
  machine step `step_id`, on the run's ticket, through the one decision path: the Question's id, or
  why it could not be asked.
  """
  @callback ask_question(context :: map(), request :: map(), step_id :: String.t()) ::
              {:ok, String.t()} | {:error, term()}

  @doc "The ticket's answered Questions (`asked_at` and the options' `label`s), which the findings step reads."
  @callback answered_questions(context :: map()) :: [map()]

  @doc "The state a handoff moves the ticket to, which the plan's checks step names when it asks to waive checks."
  @callback handoff_state(context :: map()) :: String.t()
end
