defmodule SymphonyElixir.AgentRunner.RunFailedError do
  @moduledoc """
  An agent run that failed: what `SymphonyElixir.AgentRunner.run/3` raises on a run's error it does
  not hand back as an exit of its own. `reason` is the run's error as the code gave it, which the
  orchestrator turns into the run's end in words (`SymphonyElixir.RunEndReason.describe/2`);
  `message` is the log's line, with the ticket's ids and the raw error.
  """

  defexception [:reason, :message]

  @doc "The failure of the run of the ticket `issue_context` names (its `issue_id=… issue_identifier=…`) on `reason`."
  @spec new(String.t(), term()) :: Exception.t()
  def new(issue_context, reason) when is_binary(issue_context) do
    %__MODULE__{reason: reason, message: "Agent run failed for #{issue_context}: #{inspect(reason)}"}
  end
end
