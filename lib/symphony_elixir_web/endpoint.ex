defmodule SymphonyElixirWeb.Endpoint do
  @moduledoc """
  Phoenix endpoint for Symphony's observability and control API.
  """

  use Phoenix.Endpoint, otp_app: :symphony_elixir

  plug(Plug.RequestId)
  plug(Plug.Telemetry, event_prefix: [:phoenix, :endpoint])
  plug(SymphonyElixirWeb.Plugs.RefusedUpload)

  plug(Plug.Parsers,
    # Plug 1.21 lowered the JSON and multipart defaults from 8 MB to 1 MB; agents post larger bodies.
    parsers: [:urlencoded, {:multipart, length: 8_000_000, file_length: 8_000_000}, {:json, length: 8_000_000}],
    pass: ["*/*"],
    body_reader: {SymphonyElixirWeb.Plugs.RawBodyReader, :read_body, []},
    json_decoder: Jason
  )

  plug(Plug.MethodOverride)
  plug(Plug.Head)
  plug(SymphonyElixirWeb.Router)
end
