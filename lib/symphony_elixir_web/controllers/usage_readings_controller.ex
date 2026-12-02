defmodule SymphonyElixirWeb.UsageReadingsController do
  @moduledoc """
  The history of the providers' usage readings (`SymphonyElixir.UsageReadings`).

      GET /api/v1/usage/readings?provider=&window=&since=&until=

  answers `{"readings": [...]}`, oldest first by when Symphony received each: its `received_at`,
  `provider`, `window`, `utilization` exactly as reported, `resets_at`, `status` and the `run` that
  reported it (`id`, `ticket_id`, `ticket`, `kind`, `model`, `effort`; null for a direct read of the
  provider's usage). Every parameter is optional: `provider` and `window` keep the readings of that
  provider or window, and `since` and `until` are inclusive ISO 8601 bounds on the received time;
  another value of those is 400. The store keeps 90 days. Like the other reads of `/api/v1`, it needs
  no token.
  """

  use Phoenix.Controller, formats: [:json]

  alias Plug.Conn
  alias SymphonyElixir.{RunStore, UsageReadings}

  @spec index(Conn.t(), map()) :: Conn.t()
  def index(conn, params) do
    with {:ok, since} <- time(params["since"], "since"),
         {:ok, until} <- time(params["until"], "until"),
         filters = [provider: text(params["provider"]), window: text(params["window"]), since: since, until: until],
         # A store error raises, as the other reads' do.
         readings when is_list(readings) <- RunStore.list_usage_readings(filters) do
      json(conn, %{readings: Enum.map(readings, &UsageReadings.json/1)})
    else
      {:error, {:invalid, message}} ->
        conn
        |> put_status(400)
        |> json(%{error: %{code: "invalid_query", message: message}})
    end
  end

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_value), do: nil

  defp time(value, _name) when value in [nil, ""], do: {:ok, nil}

  defp time(value, name) do
    case is_binary(value) && DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> {:ok, at}
      _invalid -> {:error, {:invalid, "#{name} must be an ISO 8601 timestamp"}}
    end
  end
end
