defmodule SymphonyElixir.AgentTools.FailureAnswer do
  @moduledoc """
  What an agent's tool answers for an error it has no answer of its own for: a short stable `code` (a
  word) and a `message` in plain words. `SymphonyElixir.Codex.DynamicTool` answers every such error with
  it, so neither ever holds an Elixir term, the command Symphony ran or what the agent sent.

    * A command that failed (`gh`, git) says how it ended and what GitHub or the command answered
      (`SymphonyElixir.GitHub.CiRefusal`), as `github_refused`, `github_unavailable`, `git_failed` or
      `git_unavailable`; a branch with no pull request is `no_pull_request`.
    * A pull request that could not be opened for a reason Symphony found on GitHub
      (`SymphonyElixir.AgentTools.GitHub.create_pull_request/5`) says what to do next.
    * What Linear refused carries Linear's messages.
    * An argument of another shape than the tool's schema gives (`SymphonyElixir.AgentTools.ArgumentShape`)
      is `argument_shape`, with the shape wanted.
    * Any other error has its tag as `code`, and as message its sentence
      (`SymphonyElixir.ErrorSentence`), else the tag in words with the text it carries. That error is
      logged whole.

  A tool that says what failed itself takes why from `SymphonyElixir.FailureCause`, the reason
  inside its own sentence, or from `words/1`. One whose own code failed answers `crashed/1`, with
  the reference its log line and the ticket's `tool.crashed` carry.
  """

  require Logger

  alias SymphonyElixir.ErrorSentence
  alias SymphonyElixir.GitHub.CiRefusal

  @unnamed_code "tool_failed"

  @typedoc "Who pushes the run's branch: Symphony, as a run on a host reaches its handoff step, or the agent, with its push tool."
  @type pushed_by :: :handoff_step | :push_tool

  @doc "The answer for `reason`: its `code`, its `message` and, for a pull request that is open already, its `url`."
  @spec answer(term()) :: %{String.t() => String.t()}
  def answer({:pull_request_already_open, url} = reason), do: %{"code" => code(reason), "message" => words(reason), "url" => url}
  def answer(reason), do: %{"code" => code(reason), "message" => words(reason)}

  @doc "Why it failed with `reason`, in plain words."
  @spec words(term()) :: String.t()
  def words({tag, _args, _status, _output} = reason) when tag in [:gh_failed, :git_failed], do: command_words(reason)
  def words({tag, _said} = reason) when tag in [:gh_unavailable, :git_unavailable], do: CiRefusal.sentence(reason)
  def words({:ci_log_unavailable, _job_id, _refusal} = reason), do: CiRefusal.sentence(reason)

  # As the dependency audit keeps it, without the exit status, or its pull request gate, without the command.
  def words({:git_failed, args_or_status, output}),
    do: CiRefusal.sentence({:git_failed, [], if(is_integer(args_or_status), do: args_or_status, else: "unknown"), output})

  def words({:pull_request_already_open, url}),
    do:
      "This branch's pull request is already open: #{url}. No other was opened, and what is pushed to the branch goes into it. " <>
        "Change its description with {{tool:github_update_pull_request_body}}."

  def words({:argument_shape, message}), do: message

  def words({:branch_not_on_github, branch, pushed_by}),
    do: "The branch #{branch} is not on GitHub yet, so no pull request can be opened from it. #{push_first(pushed_by)}"

  def words({:no_commits_for_pull_request, branch, base, pushed_by}),
    do:
      "The branch #{branch} on GitHub has no commits that #{base || "the default branch"} does not have, so there is no pull request to open. " <>
        "Commits you made since are not pushed yet. #{push_first(pushed_by)}"

  def words({:branch_is_base, branch}),
    do:
      "This run is on #{branch}, the branch its pull request would be opened into, so there is no pull request to open from it. " <>
        "Put the work on the ticket's own branch."

  def words({:linear_graphql_errors, errors}) when is_list(errors) do
    case errors |> Enum.map(&linear_message/1) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] -> ErrorSentence.describe(:linear_graphql_errors)
      messages -> "Linear refused the request: #{Enum.join(messages, "; ")}"
    end
  end

  def words({tag, _id} = reason) when tag in [:ticket_has_no_repo, :repo_not_configured], do: words({:ticket_repo, reason})
  def words({:ticket_repo, {:ticket_has_no_repo, _issue_id}}), do: "The run's ticket names no repository."
  def words({:ticket_repo, {:repo_not_configured, _repo_key}}), do: "The repository of the run's ticket is not set up in Symphony."
  def words({:ticket_repo, _reason}), do: "Symphony could not tell which repository the run's ticket belongs to."

  def words(reason) do
    sentence = ErrorSentence.describe(reason)

    if sentence == ErrorSentence.unknown_reason_sentence() do
      Logger.warning("agent_tool.failure_without_sentence reason=#{inspect(reason, limit: 20, printable_limit: 500)}")
      "The tool did not do it: #{ErrorSentence.name(reason)}."
    else
      sentence
    end
  end

  @doc """
  The answer for a tool whose own code in Symphony failed: `tool` as the agent calls it, that the fault is
  Symphony's, and a `reference` to quote. The caller logs the error with its stacktrace and that
  `reference`, and records it on the ticket under it (`SymphonyElixir.AgentTools.ToolCrash`).
  """
  @spec crashed(String.t()) :: %{String.t() => String.t()}
  def crashed(tool) do
    reference = 4 |> :crypto.strong_rand_bytes() |> Base.encode16()

    %{
      "code" => @unnamed_code,
      "message" =>
        "Symphony itself failed while it ran `#{tool}`: the fault is in Symphony's code, not in what you sent. " <>
          "The ticket holds the error under the reference #{reference}: quote it if you report this. The same call will most likely fail again.",
      "reference" => reference
    }
  end

  defp command_words(reason) do
    if CiRefusal.no_pull_request?(reason), do: ErrorSentence.describe(reason), else: CiRefusal.sentence(reason)
  end

  defp push_first(:handoff_step),
    do: "Symphony pushes the branch itself when the run reaches its `handoff` step, and you open the pull request in that step: commit your work and end the step you are on."

  defp push_first(:push_tool), do: "Push the branch first with {{tool:github_push_branch}}, then open the pull request."

  defp linear_message(%{"extensions" => %{"userPresentableMessage" => message}}) when is_binary(message), do: message
  defp linear_message(%{"message" => message}) when is_binary(message), do: message
  defp linear_message(_error), do: nil

  defp code({:gh_failed, _args, _status, _output} = reason), do: if(CiRefusal.no_pull_request?(reason), do: "no_pull_request", else: "github_refused")
  defp code({:gh_unavailable, _said}), do: "github_unavailable"
  defp code(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp code(reason) when is_tuple(reason) and tuple_size(reason) > 0 and is_atom(elem(reason, 0)), do: reason |> elem(0) |> Atom.to_string()
  defp code(_reason), do: @unnamed_code
end
