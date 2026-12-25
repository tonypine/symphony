defmodule SymphonyElixir.Runner.HeavySteps do
  @moduledoc """
  A run's heavy steps (a build, a test run, the end-to-end tests, an Android session) take turns with those of the
  other runs on its host, which runs only so many at once (`SymphonyElixir.Infrastructure.VmLimits`, `heavy_steps`).

  The turn is a connection to the host agent's socket (`POST /run/heavy-step`, `SymphonyElixir.Runner.AgentSocket`): the
  agent answers when it comes, saying meanwhile what it waits for, and it is given back when the connection closes, so a
  run that is stopped or dies gives its turn back with it. The run's own steps at the same time share one turn.

  A host that has no such turns (an agent from before them, or none) runs the step at once, and `heavy_step.started` says
  so, with why (`without_turn`). An agent that goes while the run waits (its update restarts it) is asked again for a
  minute, then the step runs, saying so too: what keeps steps apart must not keep a run from going on.
  """

  require Logger

  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.Runner.AgentSocket

  @path "/run/heavy-step"
  @ask_again_ms 2_000
  @ask_again_for_ms 60_000
  @ticket_max 60

  @typedoc """
  A step's wait: what it waits for (the steps that run, as `SY-12's build`), then that it started, after how long; and,
  when it started with no turn given, why.
  """
  @type notice ::
          {:waiting, name :: String.t(), waiting_for :: String.t()}
          | {:started, name :: String.t(), waited_ms :: non_neg_integer()}
          | {:started, name :: String.t(), waited_ms :: non_neg_integer(), without_turn :: String.t()}

  @typedoc """
  Who asks: the host agent's socket, the ticket as the others read it, and who is told of a wait (`on_wait`), in the
  process that waits. `ask_again_ms` and `ask_again_for_ms` are for tests.
  """
  @type asker :: %{
          required(:agent_socket) => Path.t() | nil,
          required(:ticket) => String.t() | nil,
          required(:on_wait) => (notice() -> term()),
          optional(:ask_again_ms) => non_neg_integer(),
          optional(:ask_again_for_ms) => non_neg_integer()
        }

  @typedoc "A turn taken, by the process that took it; nil on a host that has none."
  @type turn :: :gen_tcp.socket() | nil

  @doc "Runs `step`, named `name`, in its turn, and answers what it answers."
  @spec run(String.t(), asker(), (-> result)) :: result when result: var
  def run(name, asker, step) when is_binary(name) and is_function(step, 0) do
    turn = take_turn(name, asker)

    try do
      step.()
    after
      give_back(turn)
    end
  end

  @doc """
  Waits for the turn of the step `name`. With `at_once: true` it does not wait, whatever runs: for a step of a run that
  holds what another's may wait for with its turn taken (the host's desktop), where both would wait for good.
  """
  @spec take_turn(String.t(), asker(), keyword()) :: turn()
  def take_turn(name, asker, opts \\ []) do
    request = %{name: name, ticket: ticket(asker.ticket), at_once: Keyword.get(opts, :at_once, false)}
    ask(request, asker, %{started: now(), waited?: false, asked_until: nil})
  end

  @doc "Gives a turn back."
  @spec give_back(turn()) :: :ok
  def give_back(nil), do: :ok
  def give_back(turn), do: :gen_tcp.close(turn)

  @doc "Keeps `turn`, the calling process's, until the process `holder` ends."
  @spec keep_until_ended(turn(), pid()) :: :ok
  def keep_until_ended(nil, _holder), do: :ok

  def keep_until_ended(turn, holder) do
    keeper =
      spawn(fn ->
        ended = Process.monitor(holder)
        receive do: ({:DOWN, ^ended, :process, _pid, _reason} -> give_back(turn))
      end)

    with {:error, _closed} <- :gen_tcp.controlling_process(turn, keeper), do: :ok
  end

  defp ask(request, asker, wait) do
    case request_turn(asker.agent_socket, request) do
      {:ok, connection, buffered} -> await(connection, buffered, request, asker, %{wait | asked_until: nil})
      {:error, reason} -> if wait.waited?, do: ask_again(request, asker, wait, reason), else: none(request, asker, wait, reason)
    end
  end

  defp request_turn(socket, request) do
    with {:ok, connection} <- AgentSocket.connect(socket) do
      body = Jason.encode!(request)
      head = "POST #{@path} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: #{byte_size(body)}\r\n\r\n"

      with :ok <- :gen_tcp.send(connection, head <> body),
           {:ok, 101, buffered} <- AgentSocket.read_answer(connection, "") do
        {:ok, connection, buffered}
      else
        refused ->
          :gen_tcp.close(connection)
          {:error, refused}
      end
    end
  end

  # One line at a time: what it waits for, each time that changes, then its turn.
  defp await(connection, buffered, request, asker, wait) do
    case :binary.split(buffered, "\n") do
      [line, rest] -> read_line(Jason.decode(line), connection, rest, request, asker, wait)
      [_incomplete] -> read_more(connection, buffered, request, asker, wait)
    end
  end

  defp read_more(connection, buffered, request, asker, wait) do
    case :gen_tcp.recv(connection, 0, :infinity) do
      {:ok, data} ->
        await(connection, buffered <> data, request, asker, wait)

      {:error, reason} ->
        :gen_tcp.close(connection)
        ask_again(request, asker, %{wait | waited?: true}, reason)
    end
  end

  defp read_line({:ok, %{"turn" => true}}, connection, _rest, request, asker, wait) do
    tell_started(request, asker, wait)
    connection
  end

  defp read_line({:ok, %{"waiting_for" => [_ | _] = running}}, connection, rest, request, asker, wait) do
    asker.on_wait.({:waiting, request.name, Enum.join(running, " and ")})
    await(connection, rest, request, asker, %{wait | waited?: true})
  end

  defp read_line(_other, connection, rest, request, asker, wait), do: await(connection, rest, request, asker, wait)

  defp ask_again(request, asker, wait, reason) do
    until = wait.asked_until || now() + Map.get(asker, :ask_again_for_ms, @ask_again_for_ms)

    if now() < until do
      Process.sleep(Map.get(asker, :ask_again_ms, @ask_again_ms))
      ask(request, asker, %{wait | asked_until: until})
    else
      none(request, asker, wait, reason)
    end
  end

  defp none(request, asker, wait, reason) do
    Logger.warning("The host gives no turn for the heavy step #{request.name}, so it runs now: #{inspect(reason)}")
    waited_ms = if wait.waited?, do: now() - wait.started, else: 0
    asker.on_wait.({:started, request.name, waited_ms, "The host gives no turn for heavy steps: #{String.slice(FailureCause.describe(reason), 0, 400)}"})
    nil
  end

  defp tell_started(request, asker, %{waited?: true, started: started}), do: asker.on_wait.({:started, request.name, now() - started})
  defp tell_started(_request, _asker, _at_once), do: :ok

  # The agent takes a ticket's name in these characters only, since other tickets show it.
  defp ticket(name) when is_binary(name) and name != "", do: name |> String.replace(~r/[^A-Za-z0-9#\/_.-]+/, "-") |> String.slice(0, @ticket_max)
  defp ticket(_none), do: "another-run"

  defp now, do: System.monotonic_time(:millisecond)
end
