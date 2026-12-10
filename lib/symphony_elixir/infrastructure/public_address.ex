defmodule SymphonyElixir.Infrastructure.PublicAddress do
  @moduledoc """
  One public address Symphony has been reached at, or is being brought up at (table
  `public_addresses`): `via` the network that carries it (`tailscale`, through Funnel, or
  `cloudflare`, through a tunnel), the `account_id` it uses there (a network account for Tailscale, a
  domain account for Cloudflare), its `hostname`, and for Cloudflare the `zone` and `subdomain` it
  was chosen as, the `zone_id`, the `cloudflare_account_id`, the `tunnel_id`, the secret that holds
  the tunnel's token (`tunnel_secret_id`) and the `dns_record_id` it set.

  `state` is `bringing_up` while a switch brings it up and checks it, `active` for the address
  Symphony gives out, `retiring` for the one it replaced while a consumer still points at it,
  `failed` when its switch failed (`reason` says why in a sentence), and `retired` once it is down.
  `checks` holds what its last check saw (`funnel`, `tunnel`, `dns`, `reachable`), `consumers` what
  moving each consumer to it answered (`github`, `linear`, `hosts`), and `port` the loopback port it
  forwards to. `SymphonyElixir.Infrastructure.Address` is the one module that writes it.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_public_addresses

  @impl true
  def prefix, do: "pad"

  @impl true
  def fields do
    ~w(via account_id hostname zone subdomain zone_id cloudflare_account_id tunnel_id tunnel_secret_id dns_record_id
       state reason checks consumers port)a
  end

  @impl true
  def append_only?, do: false
end
