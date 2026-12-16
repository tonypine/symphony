defmodule SymphonyElixir.StorePassServices do
  @moduledoc """
  `SymphonyElixir.QaAgent.PassServices` for the tests of a stepped pass, on Symphony's own stores (the
  Mac's, before QA ran only on hosts): the pass is kept in the run store
  (`SymphonyElixir.RunStore.put_qa_pass/3`) and goes on after Symphony's restart; each turn opens with the Conductor's steers and the person's
  unread messages; the pages are the Mac app's (`SymphonyElixir.QaPages`).
  """

  @behaviour SymphonyElixir.QaAgent.PassServices

  alias SymphonyElixir.Conductor.Steer
  alias SymphonyElixir.{Messages, QaAgent, QaPages, RunStore, TicketJourney}
  alias SymphonyElixir.QaAgent.PlanFacts

  @impl true
  def get_pass(context), do: RunStore.get_qa_pass(context.repo_key, context.issue_id)

  @impl true
  def put_pass(context, pass), do: RunStore.put_qa_pass(context.repo_key, context.issue_id, pass)

  @impl true
  def delete_pass(context), do: RunStore.delete_qa_pass(context.repo_key, context.issue_id)

  @impl true
  def restart_interrupted?(context, run_id) do
    runs = RunStore.list_issue_runs(context.repo_key, context.issue_id)
    is_list(runs) and Enum.any?(runs, &(Map.get(&1, :run_id) == run_id and RunStore.restart_interrupted?(&1)))
  end

  @impl true
  def turn_prompt(job, build) do
    run_id = Map.get(job, :run_id)

    run_id
    |> Steer.turn_prompt(false, build)
    |> Messages.prepend_unread(Map.get(job, :repo_key), Map.get(job.issue, :id), run_id)
  end

  @impl true
  def prompt_parts(job, parent, parts), do: QaAgent.prompt_parts(job, parent, parts)

  @impl true
  def design_checks(job), do: TicketJourney.design_checks(job.issue)

  @impl true
  def pages_text(_job), do: PlanFacts.pages()

  @impl true
  def page_start(_job, page), do: QaPages.start(page)

  @impl true
  def page_start_text(_job, start), do: QaPages.start_text(start)
end
