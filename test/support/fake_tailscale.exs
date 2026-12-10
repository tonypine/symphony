defmodule SymphonyElixir.FakeTailscale do
  @moduledoc """
  A Tailscale CLI for tests of Funnel (`SymphonyElixir.Infrastructure.Funnel`): an agent holds the
  Serve and Funnel configuration as `tailscale serve status --json` shows it, and `runner/1` answers
  `status --json`, `serve status --json`, `funnel --bg --yes --set-path P T` and
  `serve --bg --yes --set-path P T|off` as the real CLI changes it: `funnel` turns Funnel on for
  the port, `serve` turns it off. Every command is sent to the test that started it.

  `fail/2` makes the commands starting with given words answer an error with given output.
  """

  @doc "Starts the fake for this Mac's tailnet name `dns`."
  @spec start(String.t()) :: pid()
  def start(dns) do
    {:ok, pid} = Agent.start_link(fn -> %{dns: dns, web: %{}, funnel: false, failures: %{}, running: true} end)
    pid
  end

  @doc "The runner Funnel takes."
  @spec runner(pid()) :: (String.t(), [String.t()] -> {String.t(), non_neg_integer()})
  def runner(fake) do
    test = self()

    fn _cli, args ->
      send(test, {:tailscale, args})
      Agent.get_and_update(fake, &answer(&1, args))
    end
  end

  @doc "Commands starting with `words` answer `output` with status 1."
  @spec fail(pid(), [String.t()], String.t()) :: :ok
  def fail(fake, words, output), do: Agent.update(fake, &put_in(&1.failures[words], output))

  @doc "Tailscale stops (or runs again)."
  @spec running(pid(), boolean()) :: :ok
  def running(fake, running), do: Agent.update(fake, &%{&1 | running: running})

  @doc "The handlers on port 443, by path."
  @spec handlers(pid()) :: map()
  def handlers(fake), do: Agent.get(fake, & &1.web)

  @doc "Whether Funnel is on."
  @spec funnel?(pid()) :: boolean()
  def funnel?(fake), do: Agent.get(fake, & &1.funnel)

  defp answer(state, args) do
    case Enum.find(state.failures, fn {words, _output} -> List.starts_with?(args, words) end) do
      {_words, output} -> {{output, 1}, state}
      nil -> run(state, args)
    end
  end

  defp run(%{running: false} = state, _args), do: {{"Tailscale is stopped.", 1}, state}
  defp run(state, ["status", "--json"]), do: {{Jason.encode!(%{"Self" => %{"DNSName" => state.dns <> "."}}), 0}, state}

  defp run(state, ["serve", "status", "--json"]) do
    key = state.dns <> ":443"
    config = %{"Web" => %{key => %{"Handlers" => Map.new(state.web, fn {path, target} -> {path, %{"Proxy" => target}} end)}}}
    config = if state.funnel, do: Map.put(config, "AllowFunnel", %{key => true}), else: config
    {{Jason.encode!(config), 0}, state}
  end

  defp run(state, ["funnel", "--bg", "--yes", "--set-path", path, target]), do: {{"", 0}, %{state | web: Map.put(state.web, path, target), funnel: true}}
  defp run(state, ["serve", "--bg", "--yes", "--set-path", path, "off"]), do: {{"", 0}, %{state | web: Map.delete(state.web, path), funnel: false}}
  defp run(state, ["serve", "--bg", "--yes", "--set-path", path, target]), do: {{"", 0}, %{state | web: Map.put(state.web, path, target), funnel: false}}
  defp run(state, _args), do: {{"unknown command", 1}, state}
end
