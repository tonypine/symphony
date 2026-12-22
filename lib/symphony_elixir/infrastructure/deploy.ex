defmodule SymphonyElixir.Infrastructure.Deploy do
  @moduledoc """
  One version of a repository's app on a host (table `deploys`; `SymphonyElixir.Infrastructure.Deploys`): the
  environment and the revision it was made from, its `commit`, who started it (`started_by`) and its `plan`,
  frozen when it started: the images by digest, the Compose projects, the service the address reaches and the
  address itself (`SymphonyElixir.Infrastructure.DeployPlan`).

  Its `kind` is `deploy`, or `adopted` for an app a person started by hand that Symphony took over
  (`SymphonyElixir.Infrastructure.Adoption`). `host_id` is where it runs and `from_host_id` where the one it
  replaces runs. Its `state` is `running`, then `live` or `failed`; a live one becomes `replaced` once the next
  is live. While it runs, `stage` is what Symphony does: `tunnel`, `host` (its agent carries it out), `address`,
  or `undo` after a failure past the address. A live one is in `stop` until its host says the version before is gone, then
  in `undo_migrations` when a person asked for that. `steps` are what a person follows (`name`, `state`, `started_at`,
  `seconds`), `cause` and `output` why it failed and what the failed part printed, `migration_output` what the
  migration printed. `trouble` is what is still to be done after it ended and was refused, which is tried again: the address put back
  (a failed one in the stage `undo`, up until then), an old DNS record removed, an app by hand removed. An adoption
  that runs is in the stage `adopt`. `address` is what it did to the public address, `more_addresses` what it did to those
  of its other web apps (`SymphonyElixir.Infrastructure.DeployAddresses`), `cleanup` the DNS records it left to
  remove, `retry` how often what is left was refused and when it is tried next (`tries`, `at`), and `finished_at`
  when it ended. `address_check` is what Symphony found wrong with its address since
  (`SymphonyElixir.Infrastructure.AddressKeeper`).

  One with a `move_id` is the version of a site on the host it moves to (`SymphonyElixir.Infrastructure.EnvironmentMove`):
  its agent holds it until the site's data is there, and once its address answers it waits in the stage `ready`, as the
  move makes it live together with the data that takes the site's writes from then on.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_deploys

  @impl true
  def prefix, do: "dep"

  @impl true
  def fields do
    ~w(environment_id revision_id host_id from_host_id kind commit started_by plan state stage stage_at steps cause output
       migration_output trouble retry address more_addresses cleanup finished_at address_check move_id)a
  end

  @impl true
  def append_only?, do: false
end
