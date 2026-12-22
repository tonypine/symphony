defmodule SymphonyElixirWeb.AgentVmSessionController do
  @moduledoc """
  The VM agent's side of a live session (`SymphonyElixir.Infrastructure.VmSession`), on the agent channel and
  with the agent's credential: a VM reaches its own sessions only. The session itself comes on the command
  stream (`session.open`); its bytes never go down it.

      GET  /agent/sessions/:id/input                    -> a stream of frames, one JSON object a line, the size first
      POST /agent/sessions/:id/output  {frames: [...]}  -> {"ok"}

  `404` once Symphony ended the session or restarted: the agent ends it.
  """

  use Phoenix.Controller, formats: [:json]

  import SymphonyElixirWeb.VmSessionStream, only: [answer: 2]

  alias Plug.Conn
  alias SymphonyElixir.Infrastructure.VmSession
  alias SymphonyElixirWeb.VmSessionStream

  @spec input(Conn.t(), map()) :: Conn.t()
  def input(conn, %{"id" => id}) do
    case VmSession.attach(id, conn.assigns.host.id) do
      {:ok, waiting} -> VmSessionStream.stream(conn, waiting, :vm_session_input, &Map.has_key?(&1, "end"), {VmSession.find_process(id), %{"end" => true}})
      code -> answer(conn, code)
    end
  end

  @spec output(Conn.t(), map()) :: Conn.t()
  def output(conn, %{"id" => id, "frames" => frames}) when is_list(frames), do: answer(conn, VmSession.put_output(id, conn.assigns.host.id, frames))
  def output(conn, _params), do: answer(conn, :invalid)
end
