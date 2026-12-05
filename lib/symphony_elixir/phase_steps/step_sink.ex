defmodule SymphonyElixir.PhaseSteps.StepSink do
  @moduledoc """
  Where the step walker (`SymphonyElixir.PhaseSteps`) writes what it records and reads what it needs
  of earlier steps. The walker runs in two places: on the Mac (`SymphonyElixir.PhaseSteps.LocalSink`,
  the ticket's own ledger and artifact store) and inside a remote runner, which has no ledger and
  buffers its reports for the Run API. The context's `:sink` is the module that does it.
  """

  @typedoc "What a kept artifact is: its `kind`, its `label` and the file `extension` of its bytes."
  @type artifact_meta :: %{kind: String.t(), label: String.t(), extension: String.t()}

  @typedoc "What an event carries besides its payload: the `artifacts` it kept and the `head_sha` it passed on."
  @type event_opt :: {:artifacts, [String.t()]} | {:head_sha, String.t() | nil}

  @doc "Records a ticket event of `type` with `payload`, with the artifacts it kept (`keep_artifact/3`) and head on it."
  @callback record_event(context :: map(), type :: String.t(), payload :: map(), opts :: [event_opt()]) :: :ok

  @doc "Keeps `bytes` as an artifact; the ids it kept (none when it could not)."
  @callback keep_artifact(context :: map(), bytes :: binary(), meta :: artifact_meta()) :: [String.t()]

  @doc """
  The run's step events (`step.started`, `step.completed`, and the phase marks around them) as the
  walker reads them to skip a step that already passed, to run the failed tests first and to go on
  where a run stopped. Oldest first.
  """
  @callback step_events(context :: map()) :: [map()]
end
