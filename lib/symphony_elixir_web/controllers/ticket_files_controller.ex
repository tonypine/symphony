defmodule SymphonyElixirWeb.TicketFilesController do
  @moduledoc """
  Receives the files a person attaches to tickets (`SymphonyElixir.TicketFiles`), one a request:

      PUT /api/v1/control/files/:sha256   the file's bytes, as application/octet-stream -> {"sha256", "bytes"}

  The file is kept a day under its SHA-256, for the ticket or the message that names it in its
  `attachments`. Sending the same file again answers the same. `422` for a body whose SHA-256 is not
  the address's (`sha256_differs`) or an address that is no SHA-256 (`invalid_sha256`), `413` over the
  largest file Symphony keeps (`ledger.artifact_max_bytes`).
  """

  use Phoenix.Controller, formats: [:json]

  alias Plug.Conn
  alias SymphonyElixir.TicketFiles.Uploads

  @part_bytes 8_388_608

  @spec put(Conn.t(), map()) :: Conn.t()
  def put(conn, %{"sha256" => sha256}) do
    received = Uploads.receiving_file()

    with {:ok, conn} <- receive_body(conn, received, 0),
         {:ok, bytes} <- Uploads.keep(received, sha256) do
      json(conn, %{sha256: sha256, bytes: bytes})
    else
      {:refused, conn, status, code, message} ->
        File.rm(received)
        refuse(conn, status, code, message)

      {:error, :invalid_sha256} ->
        refuse(conn, 422, "invalid_sha256", "The address ends with the file's SHA-256: 64 lowercase hex characters")

      {:error, :sha256_differs} ->
        refuse(conn, 422, "sha256_differs", "The body's SHA-256 is not the one in the address")
    end
  end

  # An empty file is a file too: the first write makes it.
  defp receive_body(conn, file, size) do
    case Conn.read_body(conn, length: @part_bytes) do
      {:error, reason} -> {:refused, conn, 400, "body_unread", "The file could not be read whole: #{inspect(reason)}"}
      {status, data, conn} -> receive_part(status, conn, file, data, size + byte_size(data))
    end
  end

  defp receive_part(status, conn, file, data, size) do
    if size > Uploads.max_bytes() do
      {:refused, conn, 413, "too_large", "A file is at most #{Uploads.max_bytes()} bytes"}
    else
      case File.write(file, data, [:append]) do
        :ok when status == :more -> receive_body(conn, file, size)
        :ok -> {:ok, conn}
        {:error, reason} -> {:refused, conn, 500, "unwritten", "The file could not be written: #{:file.format_error(reason)}"}
      end
    end
  end

  defp refuse(conn, status, code, message), do: conn |> put_status(status) |> json(%{error: %{code: code, message: message}})
end
