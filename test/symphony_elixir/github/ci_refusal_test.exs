defmodule SymphonyElixir.GitHub.CiRefusalTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.CiRefusal

  test "a refusal carries what GitHub or gh said, never a bare status" do
    assert CiRefusal.sentence({:gh_failed, ["api"], 1, "Resource not accessible\n(HTTP 403)\n"}) == "gh ended with status 1. GitHub answered: Resource not accessible (HTTP 403)"
    assert CiRefusal.sentence({:gh_failed, ["api"], 4, ""}) == "gh ended with status 4 and printed nothing."
    assert CiRefusal.sentence({:gh_unavailable, "no such file"}) == "Symphony could not run gh: no such file"
    assert CiRefusal.sentence(:invalid_ci_run_payload) == "GitHub's answer could not be read: :invalid_ci_run_payload"
    assert CiRefusal.sentence({:no_failed_jobs, "attempt 2 of run 9"}) == "No failed GitHub Actions job to read in attempt 2 of run 9."
  end

  test "what failed is followed by GitHub's words, or by Symphony's sentence for a reason that is not GitHub's" do
    gone = {:ci_log_unavailable, "7", {:gh_failed, ["api"], 1, "gh: Gone (HTTP 410)"}}

    assert CiRefusal.describe_failure("The log is missing.", gone) ==
             "The log is missing. The log of job 7 could not be read. gh ended with status 1. GitHub answered: gh: Gone (HTTP 410)"

    assert CiRefusal.describe_failure("The log is missing.", :gh_down) == "The log is missing. GitHub could not be reached."
  end
end
