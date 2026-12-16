defmodule SymphonyElixirWeb.HostCommandController do
  @moduledoc """
  The CLI's side of a command on a Linux host (`SymphonyElixir.Infrastructure.HostCommand`), under the
  control API and its token. The command is started by `POST …/hosts/ssh_sessions`
  (`SymphonyElixirWeb.InfrastructureController`), and its session id names it here:

      POST …/hosts/ssh_sessions/:id/input       {offset, data, last}  -> {"ok"}: its standard input, base64
      GET  …/hosts/ssh_sessions/:id/output?after=<number>             -> {"pieces": [{number, stream, data}], "ending": {exit_status, cause} | null}
      POST …/hosts/ssh_sessions/:id/keep_alive                        -> {"ok"}

  Refusals and waits are `SymphonyElixirWeb.HostCommandAnswer`'s. The router keeps Phoenix from logging
  these requests (`log: false`), and nothing here records what they carry.
  """

  use Phoenix.Controller, formats: [:json]

  import SymphonyElixirWeb.HostCommandAnswer

  alias Plug.Conn
  alias SymphonyElixir.Infrastructure.HostCommand

  @spec put_input(Conn.t(), map()) :: Conn.t()
  def put_input(conn, %{"id" => id} = params) do
    answer =
      with {:ok, offset} <- count(params, "offset"),
           {:ok, data} <- bytes(params) do
        wait(fn -> HostCommand.put_input(id, offset, data, params["last"] == true) end, &(&1 == :full))
      end

    answer(conn, answer)
  end

  @spec read_output(Conn.t(), map()) :: Conn.t()
  def read_output(conn, %{"id" => id} = params) do
    answer =
      with {:ok, number} <- count(params, "after"),
           look = fn -> HostCommand.read_output(id, number) end,
           {:ok, output} <- wait(look, &match?({:ok, %{pieces: [], ending: nil}}, &1)) do
        {:ok, %{pieces: Enum.map(output.pieces, &%{&1 | data: Base.encode64(&1.data)}), ending: output.ending}}
      end

    answer(conn, answer)
  end

  @spec keep_alive(Conn.t(), map()) :: Conn.t()
  def keep_alive(conn, %{"id" => id}), do: answer(conn, HostCommand.keep_alive(id))
end
