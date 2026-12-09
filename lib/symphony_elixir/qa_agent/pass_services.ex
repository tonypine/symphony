defmodule SymphonyElixir.QaAgent.PassServices do
  @moduledoc """
  What a stepped QA pass (`SymphonyElixir.QaAgent.Steps`) asks of the place it runs in, beside its
  QA driver and its step sink: where it keeps where it stands between two steps, how it puts the
  Gallery pictures on the ticket's history, the text Symphony adds around each step's prompt, the
  plan's design checks, and the pages the app opens on.

  On the Mac (`SymphonyElixir.QaAgent.PassServices.Local`) these are Symphony's own stores and
  the Mac app's pages; in a host's sandbox (`SymphonyElixir.QaAgent.PassServices.Remote`) a file
  beside the workspace, the runner's reports, what dispatch computed for the pass and the product's
  launch settings. `Steps` takes the module as `opts[:qa_pass_services]`.

  Each callback is given the pass's step context (`SymphonyElixir.PhaseSteps`' context, with
  `repo_key`, `issue_id`, `run_id`, `workspace` and whatever `opts[:qa_step_context]` added).
  """

  @typedoc "Where a pass stands between two steps, as `Steps` keeps it."
  @type pass :: map()

  @doc "The pass kept for the context's ticket (`put_pass/2`), nil when none."
  @callback get_pass(context :: map()) :: pass() | nil

  @doc "Keeps where the pass stands, for a run that goes on after an interruption."
  @callback put_pass(context :: map(), pass()) :: :ok | {:error, term()}

  @doc "Forgets the kept pass."
  @callback delete_pass(context :: map()) :: :ok | {:error, term()}

  @doc "Whether the run `run_id` that kept the pass was interrupted (so the pass goes on where it stood)."
  @callback restart_interrupted?(context :: map(), run_id :: String.t() | nil) :: boolean()

  @doc """
  Puts the Gallery pictures `files` (paths under the workspace) on the ticket's history as one
  `evidence` event with `caption`: how many it kept, or why it could not record the event.
  """
  @callback keep_pictures(context :: map(), files :: [String.t()], caption :: String.t()) ::
              {:ok, non_neg_integer()} | {:error, term()}

  @doc "The prompt of a turn: `build` gives the step's own, which the place may open with what waits for the run."
  @callback turn_prompt(job :: map(), build :: (-> String.t())) :: String.t()

  @doc "The parts of the QA prompt a step reads (`SymphonyElixir.QaAgent.prompt_parts/3`)."
  @callback prompt_parts(job :: map(), parent :: map() | nil, parts :: [atom()]) :: String.t()

  @doc "The plan's checks the design check judges (`SymphonyElixir.TicketJourney.design_checks/1`)."
  @callback design_checks(job :: map()) :: [map()]

  @doc "The pages the app opens on, as the plan's facts list them."
  @callback pages_text(job :: map()) :: String.t()

  @doc "Where a setting's `page` opens the app (`%{view: name}`, `%{ticket: identifier}` or both), nil when it names nowhere."
  @callback page_start(job :: map(), page :: term()) :: map() | nil

  @doc "A start place (`page_start/2`) as a person reads it."
  @callback page_start_text(job :: map(), start :: map()) :: String.t()
end
