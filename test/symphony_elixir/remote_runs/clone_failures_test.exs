defmodule SymphonyElixir.RemoteRuns.CloneFailuresTest do
  # Why the last attempt to make a repository's clone failed (SymphonyElixir.RemoteRuns.CloneFailures).
  use ExUnit.Case, async: false

  alias SymphonyElixir.RemoteRuns.CloneFailures

  setup do
    on_exit(fn -> CloneFailures.erase_unlisted([]) end)
  end

  test "a failure is read for the clone it was for, until it is erased" do
    assert CloneFailures.get_reason("web", "/clones/acme/web") == nil

    :ok = CloneFailures.record("web", "/clones/acme/web", "git exited with status 128")
    assert CloneFailures.get_reason("web", "/clones/acme/web") == "git exited with status 128"
    # Settings that name another folder since: that clone has had no attempt.
    assert CloneFailures.get_reason("web", "/elsewhere/acme/web") == nil

    :ok = CloneFailures.record("web", "/clones/acme/web", "another clone or fetch of it is still under way")
    assert CloneFailures.get_reason("web", "/clones/acme/web") == "another clone or fetch of it is still under way"

    :ok = CloneFailures.erase("web")
    assert CloneFailures.get_reason("web", "/clones/acme/web") == nil
  end

  test "the failures of repositories the settings no longer name are erased" do
    :ok = CloneFailures.record("web", "/clones/acme/web", "git exited with status 128")
    :ok = CloneFailures.record("gone", "/clones/acme/gone", "git exited with status 128")

    :ok = CloneFailures.erase_unlisted(["web", "api"])

    assert CloneFailures.get_reason("web", "/clones/acme/web") == "git exited with status 128"
    assert CloneFailures.get_reason("gone", "/clones/acme/gone") == nil
  end

  test "the application runs the one server that owns the table" do
    assert {:error, {:already_started, _pid}} = CloneFailures.start_link()
  end
end
