defmodule SymphonyElixirWeb.AgentCommandStreamController do
  @moduledoc """
  A host's command stream on the agent channel: what Symphony sends the runs placed on the host
  (`SymphonyElixir.Infrastructure.CommandStream`), pushed the moment it is sent.

      GET  /agent/commands            (Last-Event-ID: <id>?)  -> text/event-stream
      POST /agent/commands/:id/ack                           -> {"id"}
      POST /agent/commands/:id/decline  {"reason", "permanent"?, "code"?, "agent_started_at"?, "step"?} -> {"id"}

  The agent holds the stream open. Each command is one message, its `id:` the command's id and its
  `data:` the command as JSON (`id`, `type`, `run_id` and the fields of its type). On connect come
  the commands not yet acked whose id is above the `Last-Event-ID` the agent resumes from (all of
  them without it), then each command as it is sent, and the answers the host's runs got that its
  agent never acked (`SymphonyElixir.RemoteRuns.Control.connect/2`). A `: ping` comment every 15
  seconds keeps an idle stream open through Tailscale Serve. The name the stream came at (its `Host`)
  tells Symphony's address which of its names the host uses (`SymphonyElixir.Infrastructure.Address.host_reached/3`). A second stream of the same host ends
  the first; a write that fails ends the response and the host's connection.

  The agent acks a command once its driver accepted it, and declines one no runner on the host will
  take, saying why (`reason`: a steer for a run the host no longer runs), and whether no start can
  succeed on the host until a person acts (`permanent: true`, with when the declining agent started,
  `agent_started_at`, which the refusal lasts as long as) or the host has no place left for the run (`code` `full`);
  anything else is transient. Either
  way the command is not sent again (`SymphonyElixir.RemoteRuns.Control.decline/4`). All need the agent's credential
  (`SymphonyElixirWeb.Plugs.AgentCredential`), and the router keeps Phoenix from logging them
  (`log: false`). A refusal is `{"error": {"code", "message"}}`: `404` for a command the host has not
  waiting, `422` for an id that is not a command's or a decline without a reason.
  """

  use Phoenix.Controller, formats: [:json]

  alias Plug.Conn
  alias SymphonyElixir.Infrastructure.{Address, CommandStream}
  alias SymphonyElixir.RemoteRuns.Control

  @keep_alive_ms 15_000

  @doc """
  The name and port the host reached Symphony at, from its `Host` header (`name` on 443,
  `name:port` on another), lowercased; the connection's host when the header has none. A tailnet
  name reached over the tailnet (Tailscale Serve), not through Funnel (whose requests carry
  `Tailscale-Funnel-Request`), is `tailnet:<name>`: the same name and port as the Funnel address,
  but not one of Symphony's public addresses, so a switch leaves the host there.
  """
  @spec reached_at(Conn.t()) :: String.t()
  def reached_at(conn) do
    host =
      case Conn.get_req_header(conn, "host") do
        [host | _rest] when host != "" -> host |> String.downcase() |> String.replace_suffix(":443", "")
        _none -> conn.host
      end

    # Tailscale sets the header on every request Funnel proxies and on no other, and drops one a
    # client sent: `addTailscaleIdentityHeaders` in ipn/ipnlocal/serve.go (1.106.4, commit
    # 88274021a), lines 1170-1185: delHeaderVariants(…, "Tailscale-Funnel-Request", …), then
    # `if c.Funnel != nil { r.Out.Header.Set("Tailscale-Funnel-Request", "?1") }`; the serve proxy
    # calls it for each request (line 1021).
    tailnet? = host |> String.split(":") |> hd() |> String.ends_with?(".ts.net") and Conn.get_req_header(conn, "tailscale-funnel-request") == []
    if tailnet?, do: "tailnet:" <> host, else: host
  end

  @spec index(Conn.t(), map()) :: Conn.t()
  def index(conn, _params) do
    host_id = conn.assigns.host.id
    {:ok, commands} = Control.connect(host_id, last_event_id(conn))
    :ok = Address.host_reached(host_id, reached_at(conn))
    interval = keep_alive_ms()

    conn
    |> put_resp_content_type("text/event-stream", nil)
    |> put_resp_header("cache-control", "no-cache")
    |> send_chunked(200)
    |> stream(%{host_id: host_id, pending: commands, interval: interval, timer: schedule_keep_alive(interval)})
  end

  @spec ack(Conn.t(), map()) :: Conn.t()
  def ack(conn, %{"id" => id}) do
    with {command_id, ""} <- Integer.parse(id),
         {:ok, command} <- Control.acknowledge(conn.assigns.host.id, command_id) do
      json(conn, %{id: command.id})
    else
      {:error, :not_found} -> refuse(conn, 404, :not_found)
      _not_an_id -> refuse(conn, 422, :invalid_command_id)
    end
  end

  @spec decline(Conn.t(), map()) :: Conn.t()
  def decline(conn, %{"id" => id} = params) do
    with {command_id, ""} <- Integer.parse(id),
         reason when is_binary(reason) and reason != "" <- Map.get(params, "reason"),
         {:ok, command} <- Control.decline(conn.assigns.host.id, command_id, reason, permanence(params), step(params)) do
      json(conn, %{id: command.id})
    else
      {:error, :not_found} -> refuse(conn, 404, :not_found)
      {_command_id, _rest} -> refuse(conn, 422, :invalid_command_id)
      :error -> refuse(conn, 422, :invalid_command_id)
      _no_reason -> refuse(conn, 422, :missing_reason)
    end
  end

  defp permanence(%{"permanent" => true} = params), do: {:permanent, agent_started_at(params)}
  defp permanence(%{"code" => "full"}), do: :full
  defp permanence(_params), do: :transient

  # The setup step of a run's start the decline came in (`SymphonyElixir.RemoteRuns.SetupSteps`).
  defp step(%{"step" => step}) when is_binary(step) and step != "", do: step
  defp step(_params), do: nil

  defp agent_started_at(%{"agent_started_at" => started_at}) when is_binary(started_at), do: started_at
  defp agent_started_at(_params), do: nil

  @doc "How often an open stream sends its keep-alive comment, in milliseconds: 15 seconds unless configured (tests)."
  @spec keep_alive_ms() :: pos_integer()
  def keep_alive_ms, do: Application.get_env(:symphony_elixir, :agent_command_stream_keep_alive_ms, @keep_alive_ms)

  # The commands waiting on connect go first, in order; then each message as it comes.
  defp stream(conn, %{pending: [command | rest]} = stream), do: write(conn, message(command), %{stream | pending: rest})

  defp stream(conn, stream) do
    receive do
      {CommandStream, :command, command} ->
        write(conn, message(command), stream)

      {CommandStream, :replaced} ->
        Process.cancel_timer(stream.timer)
        conn

      {__MODULE__, :keep_alive} ->
        write(conn, ": ping\n\n", %{stream | timer: schedule_keep_alive(stream.interval)})
    end
  end

  defp write(conn, data, stream) do
    case chunk(conn, data) do
      {:ok, conn} ->
        stream(conn, stream)

      {:error, _reason} ->
        Process.cancel_timer(stream.timer)
        :ok = CommandStream.disconnect(stream.host_id)
        conn
    end
  end

  defp message(command), do: "id: #{command.id}\ndata: #{Jason.encode!(command)}\n\n"

  defp schedule_keep_alive(interval), do: Process.send_after(self(), {__MODULE__, :keep_alive}, interval)

  defp last_event_id(conn) do
    with [value] <- get_req_header(conn, "last-event-id"),
         {id, ""} <- Integer.parse(String.trim(value)) do
      id
    else
      _none -> nil
    end
  end

  defp refuse(conn, status, code) do
    conn
    |> put_status(status)
    |> json(%{error: %{code: to_string(code), message: "The command stream refused the request (#{code})."}})
  end
end
