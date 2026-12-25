defmodule SymphonyElixir.GitHub.CiRefusalTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.CiRefusal

  test "a refusal carries what GitHub or gh said, never a bare status" do
    assert CiRefusal.sentence({:gh_failed, ["api"], 1, "Resource not accessible\n(HTTP 403)\n"}) == "GitHub answered: Resource not accessible (HTTP 403) (gh ended with status 1)."
    assert CiRefusal.sentence({:gh_failed, ["api"], 4, ""}) == "gh ended with status 4 and printed nothing."
    assert CiRefusal.sentence({:gh_unavailable, "no such file"}) == "Symphony could not run gh: no such file"
    assert CiRefusal.sentence(:invalid_ci_run_payload) == "GitHub's answer could not be read: invalid ci run payload."
    assert CiRefusal.sentence({:no_failed_jobs, "attempt 2 of run 9"}) == "No failed GitHub Actions job to read in attempt 2 of run 9."
  end

  test "a git command's refusal carries what git and GitHub said, without its advice, a credential or this Mac's home folder" do
    output = "remote: \nremote: error: GH006: Protected branch update failed\nhint: See 'git push --help'\nfatal: 'https://x:token@github.com/a/b' in #{Path.expand("~")}/clone\n"

    assert CiRefusal.sentence({:git_failed, ["push", "origin", "b"], 128, output}) ==
             "git answered: remote: error: GH006: Protected branch update failed fatal: 'https://github.com/a/b' in ~/clone (it ended with status 128)."

    assert CiRefusal.sentence({:git_failed, ["push"], 1, "\n"}) == "git ended with status 1 and printed nothing."
    assert CiRefusal.sentence({:git_unavailable, "no such file"}) == "Symphony could not run git: no such file"
  end

  test "what failed is followed by GitHub's words, or by Symphony's sentence for a reason that is not GitHub's" do
    gone = {:ci_log_unavailable, "7", {:gh_failed, ["api"], 1, "gh: Gone (HTTP 410)"}}

    assert CiRefusal.describe_failure("The log is missing.", gone) ==
             "The log is missing. The log of job 7 could not be read. GitHub answered: gh: Gone (HTTP 410) (gh ended with status 1)."

    assert CiRefusal.describe_failure("The log is missing.", :gh_down) == "The log is missing. GitHub could not be reached."
  end
end
