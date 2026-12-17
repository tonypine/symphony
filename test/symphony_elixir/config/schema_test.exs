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

  test "the project's server has no `runs` rule: it runs on Symphony's host" do
    refute Map.has_key?(%DevServer{}, :runs)
    refute Map.has_key?(DevServer.changeset(%DevServer{}, %{"runs" => "symphony_host"}).changes, :runs)
  end

  test "the Conductor lists every junction in the order a ticket meets them" do
    assert Schema.Conductor.junctions() == ~w(grooming after_coding after_qa_fail after_qa_blocked after_rework after_run_failed before_merge message sub_ticket_ended final_check child_message)
  end
end
