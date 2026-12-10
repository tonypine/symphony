defmodule SymphonyElixir.Config.ParsedTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.{Cache, Parsed}

  defp counted(result) do
    test_pid = self()

    fn ->
      send(test_pid, :parsed)
      result
    end
  end

  defp parses do
    receive do
      :parsed -> 1 + parses()
    after
      0 -> 0
    end
  end

  describe "fetch/3" do
    test "parses once while the input and the surroundings stay the same, and again when either changes" do
      slot = {:test, System.unique_integer([:positive])}

      assert {stamp, :first} = Parsed.fetch(slot, %{"a" => 1}, counted(:first))
      assert {^stamp, :first} = Parsed.fetch(slot, %{"a" => 1}, counted(:not_parsed))
      assert parses() == 1

      assert {other, :second} = Parsed.fetch(slot, %{"a" => 2}, counted(:second))
      assert other != stamp
      assert parses() == 1

      name = "SYMPHONY_PARSED_TEST_#{System.unique_integer([:positive])}"
      System.put_env(name, "x")
      on_exit(fn -> System.delete_env(name) end)
      assert {_stamp, :third} = Parsed.fetch(slot, %{"a" => 2}, counted(:third))
      assert {_stamp, :third} = Parsed.fetch(slot, %{"a" => 2}, counted(:not_parsed))
      assert parses() == 1

      File.cd!(System.tmp_dir!(), fn ->
        assert {_stamp, :fourth} = Parsed.fetch(slot, %{"a" => 2}, counted(:fourth))
      end)

      assert parses() == 1
    end
  end

  describe "pinned/1" do
    test "answers every pin of a key from its first read, until the work returns" do
      assert Parsed.pin(:key, counted(:outside)) == :outside
      assert Parsed.pin(:key, counted(:outside)) == :outside
      assert parses() == 2

      assert Parsed.pinned(fn ->
               assert Parsed.pin(:key, counted(:first)) == :first
               assert Parsed.pin(:key, counted(:second)) == :first
               assert Parsed.pin(:other, fn -> Parsed.pin(:key, counted(:nested)) end) == :first
               assert Parsed.pinned(fn -> Parsed.pin(:other, counted(:inner)) end) == :first
               Parsed.pin(:key, counted(:third))
             end) == :first

      assert parses() == 1
      assert Parsed.pin(:key, counted(:after)) == :after

      assert_raise RuntimeError, fn -> Parsed.pinned(fn -> raise "work failed" end) end
      assert Parsed.pin(:key, counted(:after_raise)) == :after_raise
    end
  end

  describe "the settings" do
    test "are parsed once for many reads, and again once the workflow changes" do
      write_workflow_file!(Workflow.workflow_file_path(), workspace_root: "/tmp/parsed-test-a")

      # The first read parses; every read after it is handed the very term that parse kept.
      assert Config.settings!().workspace.root == "/tmp/parsed-test-a"
      settings = Config.settings!()
      assert :erts_debug.same(settings, Config.settings!())
      assert :erts_debug.same(settings, Config.settings_for_repo!(Config.repo_key!()))
      assert :erts_debug.same(Config.system!(), Config.system!())

      write_workflow_file!(Workflow.workflow_file_path(), workspace_root: "/tmp/parsed-test-b")
      assert Config.settings!().workspace.root == "/tmp/parsed-test-b"
      assert :erts_debug.same(Config.settings!(), Config.settings!())
    end

    test "inside Config.pinned/1 are the ones first read, whatever is written meanwhile" do
      write_workflow_file!(Workflow.workflow_file_path(), workspace_root: "/tmp/parsed-test-a")

      Config.pinned(fn ->
        before = Config.settings!()
        write_workflow_file!(Workflow.workflow_file_path(), workspace_root: "/tmp/parsed-test-b")
        assert :erts_debug.same(before, Config.settings!())
        assert {:ok, _system} = Config.system()
      end)

      assert Config.settings!().workspace.root == "/tmp/parsed-test-b"
    end

    test "an unreadable symphony.yml is the error of every read, pinned or not" do
      Workflow.set_symphony_file_path(Path.join(System.tmp_dir!(), "no-such-symphony-#{System.unique_integer([:positive])}.yml"))
      Cache.clear()

      assert {:error, reason} = Config.settings()
      assert {:error, ^reason} = Config.settings_for_repo("any")
      assert {:error, ^reason} = Config.system()
      assert Config.pinned(fn -> Config.settings() end) == {:error, reason}
    end
  end
end
