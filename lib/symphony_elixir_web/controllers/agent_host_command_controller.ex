defmodule SymphonyElixirWeb.AgentHostCommandController do
  @moduledoc """
  The host agent's side of a person's command on a Linux host
  (`SymphonyElixir.Infrastructure.HostCommand`), on the agent channel and with the agent's credential: a
  host reaches its own commands only. The command itself comes on the command stream (`host.command`).

      POST /agent/host_commands/:id/claim   {claim}                   -> {"ok"}, 409 once another has it
      GET  /agent/host_commands/:id/input?offset=<n>                  -> {"data", "end"}: base64, empty when none came in time
      POST /agent/host_commands/:id/output  {number, stream, data}    -> {"ok"}, 503 with no room yet
      GET  /agent/host_commands/:id/stop                              -> {"stop"}: waited for a few seconds
      POST /agent/host_commands/:id/end     {exit_status, cause?}     -> {"ok"}

  `404` once Symphony gave the command up or restarted: the agent ends it.
  """

  use Phoenix.Controller, formats: [:json]

  import SymphonyElixirWeb.HostCommandAnswer

  alias Plug.Conn
  alias SymphonyElixir.Infrastructure.HostCommand

  @cause_max 500

  @spec claim(Conn.t(), map()) :: Conn.t()
  def claim(conn, %{"id" => id, "claim" => claim}) when is_binary(claim) and claim != "", do: answer(conn, HostCommand.claim(id, host_id(conn), claim))
  def claim(conn, _params), do: answer(conn, :invalid)

  @spec read_input(Conn.t(), map()) :: Conn.t()
  def read_input(conn, %{"id" => id} = params) do
    answer =
      with {:ok, offset} <- count(params, "offset"),
           look = fn -> HostCommand.read_input(id, host_id(conn), offset) end,
           {:ok, input} <- wait(look, &match?({:ok, %{data: "", last?: false}}, &1)) do
        {:ok, %{data: Base.encode64(input.data), end: input.last?}}
      end

    answer(conn, answer)
  end

  @spec put_output(Conn.t(), map()) :: Conn.t()
  def put_output(conn, %{"id" => id, "stream" => stream} = params) when stream in ~w(stdout stderr) do
    answer =
      with {:ok, number} <- count(params, "number"),
           {:ok, data} <- bytes(params) do
        piece = %{number: number, stream: stream, data: data}
        wait(fn -> HostCommand.put_output(id, host_id(conn), piece) end, &(&1 == :full))
      end

    answer(conn, answer)
  end

  def put_output(conn, _params), do: answer(conn, :invalid)

  @spec stop_asked(Conn.t(), map()) :: Conn.t()
  def stop_asked(conn, %{"id" => id}) do
    with {:ok, stop?} <- wait(fn -> HostCommand.stop_asked(id, host_id(conn)) end, &(&1 == {:ok, false})) do
      {:ok, %{stop: stop?}}
    end
    |> then(&answer(conn, &1))
  end

  @spec finish(Conn.t(), map()) :: Conn.t()
  def finish(conn, %{"id" => id} = params) do
    with {:ok, exit_status} <- count(params, "exit_status") do
      HostCommand.finish(id, host_id(conn), %{exit_status: exit_status, cause: cause(params)})
    end
    |> then(&answer(conn, &1))
  end

  defp cause(%{"cause" => cause}) when is_binary(cause) and cause != "", do: String.slice(cause, 0, @cause_max)
  defp cause(_params), do: nil

  defp host_id(conn), do: conn.assigns.host.id
end
