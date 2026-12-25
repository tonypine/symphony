defmodule SymphonyElixir.GitHub.CiRefusalTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.CiRefusal

  test "a refusal carries what GitHub or gh said, never a bare status" do
    assert CiRefusal.sentence({:gh_failed, ["api"], 1, "Resource not accessible\n(HTTP 403)\n"}) == "GitHub answered: Resource not accessible (HTTP 403)"
    assert CiRefusal.sentence({:gh_failed, ["api"], 4, ""}) == "gh ended with status 4 and printed nothing."
    assert CiRefusal.sentence({:gh_unavailable, "no such file"}) == "Symphony could not run gh: no such file"
    assert CiRefusal.sentence(:invalid_ci_run_payload) == "GitHub's answer could not be read: :invalid_ci_run_payload"
  end
end
