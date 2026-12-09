defmodule SymphonyElixir.Config.SchemaTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Config.Schema.Verification.DevServer

  test "the QA review refuses a playbook PlaybookSettings refuses, naming it" do
    changeset = Schema.AutoReview.changeset(%Schema.AutoReview{}, %{"playbooks" => %{"cli" => %{"live" => %{"start_cmd" => "x"}}}})

    refute changeset.valid?
    assert {message, _} = changeset.errors[:playbooks]
    assert message =~ "auto_review.playbooks.cli.live is gone: the server a QA pass starts is a product of the repo manifest"
  end

  test "the project's server runs on Symphony's host only, the rules for Mac app QA passes retired" do
    assert DevServer.runs_values() == ~w(symphony_host)
    assert %DevServer{runs: "symphony_host"} = %DevServer{}
    assert DevServer.changeset(%DevServer{}, %{"runs" => "symphony_host"}).valid?

    for runs <- ~w(every_qa_pass live_qa_pass sometimes) do
      assert {"must be one of symphony_host", _} = DevServer.changeset(%DevServer{}, %{"runs" => runs}).errors[:runs]
    end
  end

  test "the Conductor lists every junction in the order a ticket meets them" do
    assert Schema.Conductor.junctions() == ~w(grooming after_coding after_qa_fail after_qa_blocked after_rework before_merge message sub_ticket_ended final_check child_message)
  end
end
