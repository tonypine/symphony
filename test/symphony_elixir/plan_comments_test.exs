defmodule SymphonyElixir.PlanCommentsTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Linear.Adapter
  alias SymphonyElixir.{PlanComments, SubIssueWait, Tracker}

  defmodule CommentsClient do
    def graphql(query, variables) do
      send(self(), {:graphql_called, query, variables})
      Process.get(:comments_client_result)
    end
  end

  @waiting "Waiting on sub-tickets"
  @terminal ["Done", "Canceled"]

  setup do
    write_workflow_file!(Workflow.workflow_file_path())
    SubIssueWait.reset_for_test(@waiting)
    on_exit(fn -> SubIssueWait.reset_for_test(@waiting) end)
    :ok
  end

  describe "action/3" do
    test "revises a plan under review and answers comments on an approved one" do
      settings = Config.settings!()
      backlog = [%{id: "c1", identifier: "MT-2", state: "Backlog"}]
      parent = %Issue{id: "p", identifier: "MT-1", state: "Plan Review", labels: ["breakdown"], sub_issues: backlog}

      assert PlanComments.action(parent, @terminal, settings) == :revise
      assert PlanComments.action(%{parent | sub_issues: []}, @terminal, settings) == :revise
      assert PlanComments.action(%{parent | sub_issues: [%{id: "c1", identifier: "MT-2", state: "Todo"}]}, @terminal, settings) == :answer
      assert PlanComments.action(%{parent | state: @waiting}, @terminal, settings) == :answer
      # The retired review states are no plan review state: a comment there revises nothing.
      refute PlanComments.action(%{parent | state: "In Review"}, @terminal, settings)
      refute PlanComments.action(%{parent | state: "Human Review"}, @terminal, settings)

      # Close-out, other states, other issues: nothing.
      refute PlanComments.action(%{parent | sub_issues: [%{id: "c1", identifier: "MT-2", state: "Done"}]}, @terminal, settings)
      refute PlanComments.action(%{parent | state: @waiting, sub_issues: []}, @terminal, settings)
      refute PlanComments.action(%{parent | state: "In Progress"}, @terminal, settings)
      refute PlanComments.action(%{parent | state: "Rework"}, @terminal, settings)
      refute PlanComments.action(%{parent | labels: ["feature"]}, @terminal, settings)
      refute PlanComments.action(%{parent | state: nil}, @terminal, settings)
      refute PlanComments.action(nil, @terminal, settings)
    end
  end

  describe "Linear adapter and memory tracker comment writes" do
    setup do
      Application.put_env(:symphony_elixir, :linear_client_module, CommentsClient)
      on_exit(fn -> Application.delete_env(:symphony_elixir, :linear_client_module) end)
    end

    test "posts a reply under a comment" do
      Process.put(:comments_client_result, {:ok, %{"data" => %{"commentCreate" => %{"success" => true}}}})
      assert :ok = Adapter.create_reply("parent", "c1", "Answered")
      assert_received {:graphql_called, query, %{issueId: "parent", parentId: "c1", body: "Answered"}}
      assert query =~ "SymphonyCreateReply"

      Process.put(:comments_client_result, {:ok, %{"data" => %{"commentCreate" => %{"success" => false}}}})
      assert {:error, :comment_create_failed} = Adapter.create_reply("parent", "c1", "Answered")

      Process.put(:comments_client_result, {:error, :timeout})
      assert {:error, :timeout} = Adapter.create_reply("parent", "c1", "Answered")
    end

    test "posts a comment and answers the id Linear gave it" do
      created = %{"success" => true, "comment" => %{"id" => "c9"}}
      Process.put(:comments_client_result, {:ok, %{"data" => %{"commentCreate" => created}}})
      assert {:ok, "c9"} = Adapter.create_comment_with_id("parent", "Asked")
      assert_received {:graphql_called, query, %{issueId: "parent", body: "Asked"}}
      assert query =~ "SymphonyCreateCommentWithId"

      Process.put(:comments_client_result, {:ok, %{"data" => %{"commentCreate" => %{"success" => false}}}})
      assert {:error, :comment_create_failed} = Adapter.create_comment_with_id("parent", "Asked")

      Process.put(:comments_client_result, {:error, :timeout})
      assert {:error, :timeout} = Adapter.create_comment_with_id("parent", "Asked")
    end

    test "the memory tracker records comments with their id and replies" do
      Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
      on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_create_comment_result) end)

      assert {:ok, "memory-comment-" <> _suffix} = Tracker.create_comment_with_id("parent", "Asked")
      assert_received {:memory_tracker_comment, "parent", "Asked"}

      assert :ok = Tracker.create_reply("parent", "c1", "Answered")
      assert_received {:memory_tracker_reply, "parent", "c1", "Answered"}

      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, {:error, :boom})
      assert {:error, :boom} = Tracker.create_reply("parent", "c1", "Answered")
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, {:error, :boom})
      assert {:error, :boom} = Tracker.create_comment_with_id("parent", "Asked")
    end
  end
end
