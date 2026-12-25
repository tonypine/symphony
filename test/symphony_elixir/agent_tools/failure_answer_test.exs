defmodule SymphonyElixir.AgentTools.FailureAnswerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.AgentTools.FailureAnswer

  @body "Closes MA-43.\n\n## What it does"

  # What `gh pr create` prints for each refusal, asked with a whole body.
  defp refused(output), do: FailureAnswer.answer({:gh_failed, ["pr", "create", "--head", "auto/MA-43", "--body", @body], 1, output})

  test "a failed GitHub command answers what GitHub said and how it ended, never the command" do
    for {output, said} <- [
          {"Warning: 2 uncommitted changes\n\npull request create failed: GraphQL: Head sha can't be blank, Head ref must be a branch (createPullRequest)\n",
           "pull request create failed: GraphQL: Head sha can't be blank, Head ref must be a branch (createPullRequest)"},
          {"a pull request for branch \"auto/MA-43\" into branch \"main\" already exists:\nhttps://github.com/a/b/pull/32\n",
           "a pull request for branch \"auto/MA-43\" into branch \"main\" already exists: https://github.com/a/b/pull/32"},
          {"pull request create failed: GraphQL: No commits between main and auto/MA-43 (createPullRequest)\n",
           "pull request create failed: GraphQL: No commits between main and auto/MA-43 (createPullRequest)"},
          {"HTTP 502: Bad Gateway (https://api.github.com/graphql)\n", "HTTP 502: Bad Gateway (https://api.github.com/graphql)"}
        ] do
      assert refused(output) == %{"code" => "github_refused", "message" => "GitHub answered: #{said} (gh ended with status 1)."}
    end

    assert refused("") == %{"code" => "github_refused", "message" => "gh ended with status 1 and printed nothing."}
    assert refused("no pull requests found for branch \"auto/MA-43\"") == %{"code" => "no_pull_request", "message" => "No pull request for this branch yet."}
    assert FailureAnswer.answer({:gh_unavailable, "no such file"}) == %{"code" => "github_unavailable", "message" => "Symphony could not run gh: no such file"}
  end

  test "a failed git command answers what git said, whatever its error kept of the command" do
    said = "git answered: fatal: no route (it ended with status 128)."
    assert FailureAnswer.answer({:git_failed, ["push", "origin", "b"], 128, "fatal: no route\n"}) == %{"code" => "git_failed", "message" => said}
    assert FailureAnswer.words({:git_failed, 128, "fatal: no route\n"}) == said
    assert FailureAnswer.words({:git_failed, ["diff"], "fatal: no route\n"}) == "git answered: fatal: no route (it ended with status unknown)."
    assert FailureAnswer.answer({:git_unavailable, "no such file"}) == %{"code" => "git_unavailable", "message" => "Symphony could not run git: no such file"}

    assert %{"code" => "ci_log_unavailable", "message" => "The log of job 7 could not be read. GitHub answered: gone" <> _rest} =
             FailureAnswer.answer({:ci_log_unavailable, "7", {:gh_failed, [], 1, "gone"}})
  end

  test "a pull request that could not be opened says what to do next" do
    url = "https://github.com/a/b/pull/32"
    assert %{"code" => "pull_request_already_open", "url" => ^url, "message" => already} = FailureAnswer.answer({:pull_request_already_open, url})
    assert already =~ "already open: #{url}. No other was opened"

    assert FailureAnswer.answer({:branch_not_on_github, "auto/MA-43", :handoff_step}) == %{
             "code" => "branch_not_on_github",
             "message" =>
               "The branch auto/MA-43 is not on GitHub yet, so no pull request can be opened from it. Symphony pushes the branch itself when the run reaches its `handoff` step, " <>
                 "and you open the pull request in that step: commit your work and end the step you are on."
           }

    assert FailureAnswer.words({:no_commits_for_pull_request, "auto/MA-43", "main", :handoff_step}) =~ "The branch auto/MA-43 on GitHub has no commits that main does not have"
    assert FailureAnswer.words({:no_commits_for_pull_request, "auto/MA-43", nil, :push_tool}) =~ "no commits that the default branch does not have"
  end

  test "what Linear refused carries Linear's messages" do
    errors = [%{"message" => "Entity not found", "extensions" => %{"userPresentableMessage" => "Could not find the issue."}}, %{"message" => "Argument Validation Error"}, :odd]

    assert FailureAnswer.answer({:linear_graphql_errors, errors}) == %{
             "code" => "linear_graphql_errors",
             "message" => "Linear refused the request: Could not find the issue.; Argument Validation Error"
           }

    assert FailureAnswer.words({:linear_graphql_errors, [%{}]}) == "Linear refused the request."
  end

  test "any other error answers its tag and a sentence, never an Elixir term, and is logged whole" do
    log =
      capture_log(fn ->
        for {reason, code, message} <- [
              {:never_heard_of_it, "never_heard_of_it", "The tool did not do it: never heard of it."},
              {{:never_heard_of_it, "example.com"}, "never_heard_of_it", "The tool did not do it: never heard of it: example.com."},
              {{:never_heard_of_it, 500, %{"body" => @body}}, "never_heard_of_it", "The tool did not do it: never heard of it 500."},
              {"The words came as they are.", "tool_failed", "The tool did not do it: The words came as they are."},
              {%{odd: true}, "tool_failed", "The tool did not do it: an error Symphony has no name for."}
            ] do
          assert FailureAnswer.answer(reason) == %{"code" => code, "message" => message}
        end
      end)

    assert log =~ "agent_tool.failure_without_sentence reason={:never_heard_of_it, 500, %{"

    assert FailureAnswer.answer({:file_stat_failed, :enoent}) == %{"code" => "file_stat_failed", "message" => "A file or command Symphony needed is missing."}
    assert FailureAnswer.words({:repo_not_configured, "shop"}) == "The repository of the run's ticket is not set up in Symphony."
  end

  test "a ticket whose repository Symphony cannot name says which way" do
    assert FailureAnswer.words({:ticket_repo, {:ticket_has_no_repo, "issue-1"}}) == "The run's ticket names no repository."
    assert FailureAnswer.words({:ticket_repo, :store_down}) == "Symphony could not tell which repository the run's ticket belongs to."
  end

  test "a cause reads inside another sentence, never as a term, and is logged whole" do
    log =
      capture_log(fn ->
        for {reason, words} <- [
              {"it is busy.", "it is busy"},
              {:enoent, "no such file or directory"},
              {{:error, :econnrefused}, "connection refused"},
              {{:error, "no list"}, "no list"},
              {:timeout, "it took longer than its time limit"},
              {:gh_down, "GitHub could not be reached"},
              {:never_heard_of_it, "never heard of it"},
              {{:agent_unreachable, "this sandbox has no host agent socket"}, "this sandbox has no host agent socket"},
              {{:relay_unanswered, :timeout}, "it gave no answer in the time it had"},
              {{:relay_unanswered, :closed}, "it closed the connection before it answered"},
              {{:relay_unanswered, :enotconn}, "it gave no answer (socket is not connected)"},
              {{:relay_refused, 503, "no slot"}, "it answered HTTP 503: no slot"},
              {{:status, 404}, "it answered HTTP 404"},
              {{:status, 500, %{"body" => @body}}, "it answered HTTP 500"},
              {{:evidence_refused, 404, "no such file"}, "evidence refused 404: no such file"},
              {{:invalid_capabilities, ["a", "b"]}, "invalid capabilities: a; b"},
              {%Req.TransportError{reason: :econnrefused}, "connection refused"},
              {%RuntimeError{message: @body}, "an error in Symphony's own code"}
            ] do
          assert FailureAnswer.cause(reason) == words
        end
      end)

    assert log =~ "agent_tool.failure_cause reason={:status, 500, %{"
  end

  test "a crash says Symphony failed and which tool it ran, with a reference of its own" do
    assert %{"code" => "tool_failed", "message" => message, "reference" => reference} = FailureAnswer.crashed("run_tests")
    assert reference =~ ~r/\A[0-9A-F]{8}\z/

    assert message ==
             "Symphony itself failed while it ran `run_tests`: the fault is in Symphony's code, not in what you sent. " <>
               "Its log holds the error under the reference #{reference}: quote it if you report this. The same call will most likely fail again."

    refute FailureAnswer.crashed("run_tests")["reference"] == reference
  end
end
