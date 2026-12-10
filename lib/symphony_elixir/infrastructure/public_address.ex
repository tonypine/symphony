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
  `step` names what a switch is doing while it brings it up ("Creating the tunnel", "Waiting for
  DNS"). `created` holds what the switch made at Cloudflare, so a failure deletes it (`tunnel`,
  `dns_record`, or `dns_previous`, what a CNAME it changed pointed at), and `left_behind` what a
  failed switch couldn't delete yet, which Symphony deletes later. A Tailscale address's `paths` holds
  the Funnel port each public path is on, when it isn't the port of its `hostname`
  (`machine.tailnet.ts.net` for 443, `machine.tailnet.ts.net:8443` for another).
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
       state reason checks consumers port step created left_behind cleanup_tries cleanup_error paths)a
  end

  @impl true
  def append_only?, do: false
end
