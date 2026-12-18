defmodule SymphonyElixirWeb.VmSessionController do
  @moduledoc """
  The person's side of a live VM session (`SymphonyElixir.Infrastructure.VmSession`): the app's Shell and Watch
  windows and `symphony vm shell`, under the control API and its token.

      POST /api/v1/control/infrastructure/sessions          {vm, kind, cols, rows, person, run_id?} -> {"session_id", "host_id", "name"}
      GET  /api/v1/control/infrastructure/sessions/:id/output?after=<number>  -> a stream of frames, one JSON object a line
      POST /api/v1/control/infrastructure/sessions/:id/input   a frame         -> {"ok"}
      POST /api/v1/control/infrastructure/sessions/:id/end                     -> {"ok"}

  A refusal to open one is `{"error": {"code": "operator_session_refused", "message"}}`, the message a person
  reads. The router keeps Phoenix from logging these requests (`log: false`), and nothing here records what
  they carry.
  """

  use Phoenix.Controller, formats: [:json]

  import SymphonyElixirWeb.VmSessionStream, only: [answer: 2]

  alias Plug.Conn
  alias SymphonyElixir.Infrastructure.VmSession
  alias SymphonyElixirWeb.VmSessionStream

  @spec open(Conn.t(), map()) :: Conn.t()
  def open(conn, %{"vm" => vm, "kind" => kind, "cols" => cols, "rows" => rows, "person" => person} = params)
      when is_binary(vm) and is_binary(kind) and is_binary(person) do
    request = %{vm: vm, kind: kind, person: person, cols: cols, rows: rows, run_id: params["run_id"]}

    case VmSession.open(request) do
      {:ok, opened} ->
        json(conn, opened)

      {:error, {:operator_session_refused, message}} ->
        conn |> put_status(422) |> json(%{error: %{code: "operator_session_refused", message: message}})
    end
  end

  def open(conn, _params), do: answer(conn, :invalid)

  @spec output(Conn.t(), map()) :: Conn.t()
  def output(conn, %{"id" => id} = params) do
    with {:ok, number} <- after_number(params["after"]),
         {:ok, kept} <- VmSession.follow(id, number) do
      gone = %{"ended" => %{"exit_status" => VmSession.lost_status(), "cause" => "Symphony lost the session."}}
      read_after = &VmSession.follow(id, &1)
      VmSessionStream.stream(conn, kept, :vm_session, &Map.has_key?(&1, "ended"), {VmSession.find_process(id), gone}, read_after, number)
    else
      code -> answer(conn, code)
    end
  end

  defp after_number(nil), do: {:ok, 0}

  defp after_number(text) when is_binary(text) do
    case Integer.parse(text) do
      {number, ""} when number >= 0 -> {:ok, number}
      _other -> :invalid
    end
  end

  @spec input(Conn.t(), map()) :: Conn.t()
  def input(conn, %{"id" => id}), do: answer(conn, VmSession.put_input(id, Map.delete(conn.body_params, "id")))

  @spec finish(Conn.t(), map()) :: Conn.t()
  def finish(conn, %{"id" => id}), do: answer(conn, VmSession.finish(id))
end
