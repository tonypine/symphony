defmodule SymphonyElixirWeb.AgentDataCopyController do
  @moduledoc """
  The two hosts' side of a copy of a site's data (`SymphonyElixir.Infrastructure.DataCopy`), on the agent channel and
  with each agent's credential: a host reaches the copies it has a part in only, and only its part. The copy itself
  comes on the command stream (`data.copy`).

      POST /agent/data_copies/:id/pieces          {number, service, data, end?, sha256?} -> {"ok"}, 503 with no room yet
      GET  /agent/data_copies/:id/pieces/:number                                         -> {"piece"}: null when it did not come in time
      POST /agent/data_copies/:id/alive                                                  -> {"ok"}
      POST /agent/data_copies/:id/end             {services} or {error}                  -> {"ok"}

  `data` is base64. `409` with the reason once the copy failed, and `404` once Symphony gave it up or restarted: the agent
  ends its part.
  """

  use Phoenix.Controller, formats: [:json]

  import SymphonyElixirWeb.HostCommandAnswer, only: [bytes: 1, count: 2, wait: 2]

  alias Plug.Conn
  alias SymphonyElixir.Infrastructure.DataCopy
  alias SymphonyElixirWeb.HostCommandAnswer

  @cause_max 2_000

  @spec put_piece(Conn.t(), map()) :: Conn.t()
  def put_piece(conn, %{"id" => id, "service" => service} = params) when is_binary(service) do
    with {:ok, number} <- count(params, "number"),
         {:ok, data} <- bytes(params) do
      piece = %{number: number, service: service, data: data, last?: params["end"] == true, sha256: params["sha256"]}
      wait(fn -> DataCopy.put_piece(id, host_id(conn), piece) end, &(&1 == :full))
    end
    |> then(&answer(conn, &1))
  end

  def put_piece(conn, _params), do: answer(conn, :invalid)

  @spec take_piece(Conn.t(), map()) :: Conn.t()
  def take_piece(conn, %{"id" => id} = params) do
    with {:ok, number} <- count(params, "number"),
         {:ok, piece} <- wait(fn -> DataCopy.take_piece(id, host_id(conn), number) end, &(&1 == {:ok, nil})) do
      {:ok, %{piece: piece && %{number: piece.number, service: piece.service, data: Base.encode64(piece.data), end: piece.last?, sha256: piece.sha256 || ""}}}
    end
    |> then(&answer(conn, &1))
  end

  @spec keep_alive(Conn.t(), map()) :: Conn.t()
  def keep_alive(conn, %{"id" => id}), do: answer(conn, DataCopy.keep_alive(id, host_id(conn)))

  @spec finish(Conn.t(), map()) :: Conn.t()
  def finish(conn, %{"id" => id, "error" => error}) when is_binary(error) and error != "",
    do: answer(conn, DataCopy.finish(id, host_id(conn), {:error, String.slice(error, 0, @cause_max)}))

  def finish(conn, %{"id" => id, "services" => %{} = services}), do: answer(conn, DataCopy.finish(id, host_id(conn), {:ok, services}))
  def finish(conn, _params), do: answer(conn, :invalid)

  defp answer(conn, {:failed, why}), do: conn |> put_status(409) |> json(%{error: %{code: "copy_failed", message: why}})
  defp answer(conn, :not_found), do: conn |> put_status(404) |> json(%{error: %{code: "not_found", message: "Symphony carries no such copy: it ended, or Symphony restarted since."}})
  defp answer(conn, answer), do: HostCommandAnswer.answer(conn, answer)

  defp host_id(conn), do: conn.assigns.host.id
end
