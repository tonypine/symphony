defmodule SymphonyElixirWeb.LinearWebhookController do
  @moduledoc """
  Receives the deliveries of Linear's workspace webhook (at Symphony's address), files a ticket Symphony
  has not seen from its `Issue` delivery (`SymphonyElixir.TicketObservation.observe_delivery/2`) and
  counts each delivery with what that did in `SymphonyElixir.Linear.Webhook.Deliveries`. The
  observation is bounded in time and never changes the answer: an accepted delivery is answered 200
  whatever it did, so Linear never retries one. A delivery about a ticket Symphony already holds is
  answered, counted and dropped, whatever it changes (its state, labels, priority, assignee, or its
  removal): Linear is only for creating tickets, and a filed ticket changes through Symphony only.
  Any other delivery, a `Comment` one included, is answered and counted, and nothing else.

  Every delivery, rejected ones included, is also written to the audit log
  (`SymphonyElixir.Linear.Audit.record_webhook_delivery/4`) with its type, action, ticket and what
  Symphony did with it: `acted_on`, `unchanged`, `dropped` or `rejected`. A rejected delivery's
  payload is unverified, so its entry holds the reason only.

  The `Linear-Signature` HMAC is the only authentication, so the route sits outside the
  same-origin and bearer-token pipelines. A rejected delivery is logged by its reason only, never
  with its payload or the secret.
  """

  use Phoenix.Controller, formats: [:json]

  require Logger

  alias Plug.Conn
  alias SymphonyElixir.Linear.{Audit, Webhook}
  alias SymphonyElixir.Linear.Webhook.Deliveries
  alias SymphonyElixir.TicketObservation
  alias SymphonyElixirWeb.Plugs.RawBodyReader

  @spec create(Conn.t(), map()) :: Conn.t()
  def create(conn, _params) do
    webhooks = Webhook.settings()

    if webhooks.enabled do
      handle_delivery(conn, webhooks)
    else
      Audit.record_webhook_delivery(%{}, :rejected, :webhooks_off)
      error_response(conn, 404, "not_found", "Linear webhooks are off")
    end
  end

  defp handle_delivery(conn, webhooks) do
    # Plug.Parsers caches the raw body of a JSON delivery; any other content type leaves it
    # unread, and an empty body fails the signature check.
    body = RawBodyReader.raw_body(conn) || ""

    case Webhook.verify(body, conn.req_headers, secret: Webhook.secret(webhooks)) do
      :ok ->
        parsed = Webhook.parse(conn.body_params)
        # Whether Symphony held the ticket is read from its record before the observation, which
        # may file it: a delivery that files a new ticket is ingest.
        filed = Audit.delivery_filed?(conn.body_params)
        observation = TicketObservation.observe_delivery(parsed, observation_opts())
        Deliveries.accepted(conn.body_params, DateTime.utc_now(), observation)
        Audit.record_webhook_delivery(conn.body_params, Audit.webhook_outcome(observation), observation, filed: filed)
        conn |> put_status(200) |> json(%{status: "accepted"})

      {:error, reason} ->
        Logger.warning("Rejected Linear webhook delivery reason=#{reason}")
        Deliveries.rejected(reason)
        Audit.record_webhook_delivery(%{}, :rejected, reason)
        error_response(conn, 401, "invalid_signature", "The webhook signature did not verify")
    end
  end

  # Tests set the observation's options (its time bound, or an observation that fails) here.
  defp observation_opts, do: Application.get_env(:symphony_elixir, :linear_webhook_observation_opts, [])

  defp error_response(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{error: %{code: code, message: message}})
  end
end
