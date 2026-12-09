defmodule SymphonyElixir.Runner.QaStepsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.Runner.{QaSteps, UiSessions}

  test "the driver takes the playbook's QA target, and the base's catalog is drawn by a pass of sessions of its own" do
    checkout = Path.join(System.tmp_dir!(), "qa-steps-base-#{System.unique_integer([:positive])}")
    File.mkdir_p!(checkout)
    on_exit(fn -> File.rm_rf(checkout) end)

    web = %{"name" => "Web", "kind" => "frontend", "platform" => "web", "path" => ".", "source" => "package.json", "ui" => %{"target" => %{"base_url" => "http://web.test"}}}
    document = %{"version" => 6, "status" => "empty", "facts_hash" => "0000000000000000", "products" => [web], "toolchain" => %{"host" => "linux"}}
    {:ok, manifest} = RepoManifest.from_document(document)
    spec = %{"run_id" => "run-base", "manifest" => document}
    context = %{ui_sessions: self(), workspace: "/w", base_branch: "dev", manifest: manifest, spec: spec}
    context = Map.merge(context, %{run_id: "run-base", agent_socket: nil})

    options = QaSteps.driver_options(context, %{playbooks: [%{kind: "cli"}, %{kind: "macos_app", appearance: "light"}]})
    assert options[:appearance] == "light"
    assert options[:base_branch] == "dev"

    assert {:ok, sessions} = options[:open_base].(checkout)
    assert UiSessions.pass_result(sessions).evidence == []
    GenServer.stop(sessions)
  end
end
