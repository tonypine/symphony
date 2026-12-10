defmodule SymphonyElixir.AgentRunner.RunFailedError do
  @moduledoc """
  An agent run that failed: what `SymphonyElixir.AgentRunner.run/3` raises on a run's error it does
  not hand back as an exit of its own. `reason` is the run's error as the code gave it, which the
  orchestrator turns into the run's end in words (`SymphonyElixir.ErrorSentence.describe/2`);
  `message` is the log's line, with the ticket's ids and the raw error.
  """

  defexception [:reason, :message]

  @doc """
  The failure of a run on `reason`, for the ticket `issue_context` names (its
  `issue_id=… issue_identifier=…`): `raise RunFailedError, issue_context: …, reason: …`.
  """
  @impl true
  def exception(opts) do
    reason = Keyword.fetch!(opts, :reason)
    %__MODULE__{reason: reason, message: "Agent run failed for #{Keyword.fetch!(opts, :issue_context)}: #{inspect(reason)}"}
  end
end
