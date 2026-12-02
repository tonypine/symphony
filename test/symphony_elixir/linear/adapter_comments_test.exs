defmodule SymphonyElixir.Linear.AdapterCommentsTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Linear.Adapter
  alias SymphonyElixir.Tracker

  defmodule CommentsClient do
    def graphql(query, variables) do
      send(self(), {:graphql_called, query, variables})
      Process.get(:comments_client_result)
    end
  end

  setup do
    write_workflow_file!(Workflow.workflow_file_path())
    :ok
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
