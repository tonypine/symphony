defmodule SymphonyElixir.FakeTailscale do
  @moduledoc """
  A Tailscale CLI for tests of Funnel (`SymphonyElixir.Infrastructure.Funnel`): an agent holds the
  Serve and Funnel configuration as `tailscale serve status --json` shows it, and `runner/1` answers
  `status --json`, `serve status --json`, `funnel --bg --yes --set-path P T` and
  `serve --bg --yes --set-path P T|off` as the real CLI changes it: `funnel` turns Funnel on for
  the port, `serve P T` turns it off, `serve P off` removes a handler (an error when there is none)
  and leaves Funnel on for the port's other handlers. A command with `--https=N` after `--yes` acts on port N, else on
  443. Every command is sent to the test that started it.

  `fail/2` makes the commands starting with given words answer an error with given output.
  """

  @doc "Starts the fake for this Mac's tailnet name `dns`."
  @spec start(String.t()) :: pid()
  def start(dns) do
    ports = %{443 => %{web: %{}, funnel: false}}
    {:ok, pid} = Agent.start_link(fn -> %{dns: dns, ports: ports, failures: %{}, running: true} end)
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

  @doc "The handlers on `port`, by path."
  @spec handlers(pid(), pos_integer()) :: map()
  def handlers(fake, port \\ 443), do: Agent.get(fake, &(&1.ports[port] || at_port()).web)

  @doc "Whether Funnel is on, on `port`."
  @spec funnel?(pid(), pos_integer()) :: boolean()
  def funnel?(fake, port \\ 443), do: Agent.get(fake, &(&1.ports[port] || at_port()).funnel)

  defp at_port, do: %{web: %{}, funnel: false}

  defp answer(state, args) do
    case Enum.find(state.failures, fn {words, _output} -> List.starts_with?(args, words) end) do
      {_words, output} -> {{output, 1}, state}
      nil -> run(state, args)
    end
  end

  defp run(%{running: false} = state, _args), do: {{"Tailscale is stopped.", 1}, state}
  defp run(state, ["status", "--json"]), do: {{Jason.encode!(%{"Self" => %{"DNSName" => state.dns <> "."}}), 0}, state}

  defp run(state, ["serve", "status", "--json"]) do
    web = for {port, %{web: web}} <- state.ports, web != %{}, into: %{}, do: {"#{state.dns}:#{port}", %{"Handlers" => Map.new(web, fn {path, target} -> {path, handler(target)} end)}}
    allowed = for {port, %{funnel: true}} <- state.ports, into: %{}, do: {"#{state.dns}:#{port}", true}
    config = %{"Web" => web}
    config = if allowed != %{}, do: Map.put(config, "AllowFunnel", allowed), else: config
    {{Jason.encode!(config), 0}, state}
  end

  defp run(state, [command, "--bg", "--yes", "--https=" <> port | rest]), do: on_port(state, String.to_integer(port), [command | rest])
  defp run(state, [command, "--bg", "--yes" | rest]), do: on_port(state, 443, [command | rest])
  defp run(state, _args), do: {{"unknown command", 1}, state}

  defp on_port(state, port, ["funnel", "--set-path", path, target]), do: change(state, port, &%{&1 | web: Map.put(&1.web, path, target), funnel: true})
  # Removing a handler leaves Funnel as it is on the port's other handlers; one that isn't there is an error.
  defp on_port(state, port, ["serve", "--set-path", path, "off"]) do
    if Map.has_key?((state.ports[port] || at_port()).web, path),
      do: change(state, port, &%{&1 | web: Map.delete(&1.web, path), funnel: &1.funnel and map_size(&1.web) > 1}),
      else: {{"error: handler does not exist", 1}, state}
  end

  defp on_port(state, port, ["serve", "--set-path", path, target]), do: change(state, port, &%{&1 | web: Map.put(&1.web, path, target), funnel: false})
  defp on_port(state, _port, _args), do: {{"unknown command", 1}, state}

  defp change(state, port, fun), do: {{"", 0}, %{state | ports: Map.put(state.ports, port, fun.(state.ports[port] || at_port()))}}

  # Serve's handler of a target: text it answers itself, or a server it proxies to.
  defp handler("text:" <> text), do: %{"Text" => text}
  defp handler(target), do: %{"Proxy" => target}
end
