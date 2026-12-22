defmodule SymphonyElixir.Runner.HeavyStepsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.HeavyStepsAgent
  alias SymphonyElixir.Runner.HeavySteps

  setup do
    root = Path.join(System.tmp_dir!(), "heavy-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    %{socket: Path.join(root, "agent.sock")}
  end

  defp asker(socket, extra \\ %{}) do
    test = self()
    Map.merge(%{agent_socket: socket, ticket: "SY-7", on_wait: &send(test, {:wait, &1}), ask_again_ms: 5, ask_again_for_ms: 200}, extra)
  end

  test "a step whose turn is there runs at once, waits for nothing, and gives its turn back when it ends", %{socket: socket} do
    HeavyStepsAgent.start(socket)

    assert HeavySteps.run("build", asker(socket), fn -> send(self(), :built) && :done end) == :done
    assert_received :built
    assert_receive {:heavy_step, %{"name" => "build", "ticket" => "SY-7", "at_once" => false}}
    assert_receive {:turn_given_back, "build"}
    refute_received {:wait, _notice}

    # One that fails gives it back too.
    assert catch_throw(HeavySteps.run("tests", asker(socket), fn -> throw(:failed) end)) == :failed
    assert_receive {:turn_given_back, "tests"}
  end

  test "a step that waits says for what, each time that changes, and that it started", %{socket: socket} do
    HeavyStepsAgent.start(socket, fn _request -> HeavyStepsAgent.turn([["SY-12's build", "SY-9's tests"], ["SY-9's tests"]]) end)

    assert HeavySteps.run("build", asker(socket), fn -> :done end) == :done
    assert_received {:wait, {:waiting, "build", "SY-12's build and SY-9's tests"}}
    assert_received {:wait, {:waiting, "build", "SY-9's tests"}}
    assert_received {:wait, {:started, "build", waited_ms}} when is_integer(waited_ms)
  end

  test "an answer that comes in pieces, with a line this runner does not know, is read whole", %{socket: socket} do
    [switched, lines] = [["SY-12's build"]] |> HeavyStepsAgent.turn() |> String.split("\r\n\r\n")
    {half, rest} = String.split_at(lines, 10)
    HeavyStepsAgent.start(socket, fn _request -> [switched <> "\r\n\r\n" <> ~s({"later":1}\n) <> half, rest] end)

    assert HeavySteps.run("build", asker(socket), fn -> :done end) == :done
    assert_received {:wait, {:waiting, "build", "SY-12's build"}}
    assert_received {:wait, {:started, "build", _waited_ms}}
  end

  test "a step runs at once on a host with no turns to give, and a run with no ticket's name is another run's", %{socket: socket} do
    log =
      capture_log(fn ->
        assert HeavySteps.run("build", asker(nil), fn -> :done end) == :done
        HeavyStepsAgent.start(socket, fn _request -> "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n" end)
        assert HeavySteps.run("build", asker(socket, %{ticket: nil}), fn -> :done end) == :done
      end)

    assert log =~ "gives no turn for the heavy step build"
    assert_receive {:heavy_step, %{"ticket" => "another-run"}}
    # It started without a turn, and says why.
    assert_received {:wait, {:started, "build", 0, "The host gives no turn for heavy steps: " <> _no_socket}}
    assert_received {:wait, {:started, "build", _waited_ms, "The host gives no turn for heavy steps: " <> _not_found}}
  end

  test "an agent that goes while a step waits is asked again, and the step runs once it stays away", %{socket: socket} do
    {:ok, asked} = Agent.start_link(fn -> 0 end)

    HeavyStepsAgent.start(socket, fn _request ->
      if Agent.get_and_update(asked, &{&1, &1 + 1}) == 0, do: HeavyStepsAgent.cut(["SY-12's build"]), else: HeavyStepsAgent.turn()
    end)

    assert HeavySteps.run("build", asker(socket, %{ticket: "pull request #7"}), fn -> :done end) == :done
    assert Agent.get(asked, & &1) == 2
    assert_received {:heavy_step, %{"ticket" => "pull-request-#7"}}
    assert_received {:wait, {:waiting, "build", "SY-12's build"}}
    assert_received {:wait, {:started, "build", _waited_ms}}

    File.rm!(socket)
    HeavyStepsAgent.start(socket, fn _request -> HeavyStepsAgent.cut(["SY-12's build"]) end)
    test = self()

    log =
      capture_log(fn ->
        gone = asker(socket, %{on_wait: fn notice -> File.rm(socket) && send(test, {:wait, notice}) end})
        assert HeavySteps.run("build", gone, fn -> :done end) == :done
      end)

    assert log =~ "so it runs now"
    assert_received {:wait, {:started, "build", _waited_ms, "The host gives no turn for heavy steps: " <> _gone}}
  end

  test "a turn kept for another process is given back when that one ends", %{socket: socket} do
    HeavyStepsAgent.start(socket)
    turn = HeavySteps.take_turn("Android session", asker(socket), at_once: true)
    assert_receive {:heavy_step, %{"at_once" => true}}
    session = spawn(fn -> receive do: (:end -> :ok) end)

    assert HeavySteps.keep_until_ended(turn, session) == :ok
    refute_receive {:turn_given_back, _name}, 50
    send(session, :end)
    assert_receive {:turn_given_back, "Android session"}

    assert HeavySteps.keep_until_ended(nil, session) == :ok
  end
end
