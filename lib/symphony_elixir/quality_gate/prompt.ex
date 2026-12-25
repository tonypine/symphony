defmodule SymphonyElixir.QualityGate.Prompt do
  @moduledoc """
  Builds the user prompt sent to LLM providers for issue scoping.

  The prompt asks the model to evaluate the issue across clarity, scope,
  ambiguity markers, and sandbox dependency, and to reply with a strict JSON
  payload of the form
  `{"score": <1-10>, "reason": "<one-sentence>", "questions": ["..."]}`.

  Beside the issue's title, labels, state and description, the prompt carries what Symphony's record
  of the ticket holds (`SymphonyElixir.TicketEvents`): every ask a person recorded, the messages a
  person sent and the notes runs wrote, oldest first.
  """

  alias SymphonyElixir.{Linear.Issue, Messages, PromptSafety, TicketEvents, TicketPlan}
  alias SymphonyElixir.TicketEvents.Event

  @record_types ["ask.recorded", "message.sent", "note"]
  @record_limit 10_000

  @system_instructions """
  You evaluate Linear issues for autonomous code-agent readiness.

  Score each issue from 1 (poor candidate) to 10 (excellent candidate) based on:
    - Clarity: well-defined problem and acceptance criteria
    - Scope: bounded surface area for a single PR
    - Ambiguity markers: words like "maybe", "investigate", "explore", open-ended questions
    - Sandbox dependency: needs production credentials, manual UI testing, real browsers, deploys
    - User walkthrough: a user-facing issue (UI, CLI output, anything a user sees or does)
      without a "## User walkthrough" section of numbered steps, each with the expected
      visible result, scores lower; so does a walkthrough step only the operator can take once
      the change is live (production, their own machine or account) instead of a step an
      end-to-end test or a QA agent can reproduce

  Reply with ONLY a single JSON object:
    {"score": <integer 1-10>, "reason": "<one short sentence>", "questions": ["<question>", "<question>", "<question>"]}

  The "questions" field is optional. Include it on the same JSON object only when
  the issue is almost ready but needs clarification.

  Clarifying questions must:
    - include 3 to 5 questions
    - be answerable in 1-2 sentences each
    - focus on missing acceptance criteria, ambiguous scope, or unspecified file/module targets

  Do not include any extra prose, code fences, or commentary.
  """

  @spec system_instructions() :: String.t()
  def system_instructions, do: @system_instructions

  @spec user_prompt(Issue.t()) :: String.t()
  def user_prompt(%Issue{} = issue) do
    record = record_lines(issue.id)
    linear_input_warnings = linear_input_warnings(issue, record)

    """
    Identifier: #{present(issue.identifier)}
    Title: #{present_linear(issue.title, "(unknown)", &PromptSafety.linear_issue_title/1)}
    Labels: #{format_labels(issue.labels)}
    State: #{present(issue.state)}

    #{format_record(record)}

    Description:
    #{present_linear(issue.description, "(no description)", &PromptSafety.linear_issue_body/1)}

    #{PromptSafety.warning_section(linear_input_warnings)}
    """
  end

  defp present(value, fallback \\ "(unknown)")
  defp present(nil, fallback), do: fallback
  defp present("", fallback), do: fallback
  defp present(value, _fallback) when is_binary(value), do: value
  defp present(value, _fallback), do: to_string(value)

  defp present_linear(value, fallback, _renderer) when value in [nil, ""], do: fallback

  defp present_linear(value, _fallback, renderer) when is_binary(value), do: renderer.(value)

  defp present_linear(value, _fallback, renderer), do: value |> to_string() |> renderer.()

  defp format_labels([]), do: "(none)"
  defp format_labels(labels) when is_list(labels), do: Enum.join(labels, ", ")
  defp format_labels(_labels), do: "(none)"

  defp record_lines(issue_id) do
    events = for %Event{} = event <- List.wrap(is_binary(issue_id) && TicketEvents.query(issue_id, types: @record_types, limit: :all)), do: event

    Enum.map(TicketPlan.labelled_ask(events), &"[Ask @ #{format_datetime(&1.at)}]\n#{&1.text}") ++
      Enum.map(Messages.outside_ask(events), &"[Message @ #{format_datetime(&1.at)}]\n#{&1.payload[:text]}") ++
      for(%Event{type: "note", payload: payload} = event <- events, payload[:status] != true, do: "[Note @ #{format_datetime(event.at)}]\n#{payload[:text]}")
  end

  defp format_record([]), do: ""

  defp format_record(lines) do
    "Symphony's record of the ticket (asks, messages and notes):\n" <> PromptSafety.linear_block(Enum.join(lines, "\n\n"), "ticket_record", @record_limit)
  end

  defp linear_input_warnings(%Issue{} = issue, record) do
    PromptSafety.warning_fields([
      {"issue.title", issue.title},
      {"issue.description", issue.description},
      {"ticket_record", Enum.join(record, "\n\n")}
    ])
  end

  defp format_datetime(%DateTime{} = datetime), do: DateTime.to_iso8601(datetime)
end
