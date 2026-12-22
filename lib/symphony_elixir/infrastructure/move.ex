defmodule SymphonyElixir.Infrastructure.Move do
  @moduledoc """
  A site going from one host to another with its data (table `moves`;
  `SymphonyElixir.Infrastructure.EnvironmentMove`): its environment, the host it was on (`from_host_id`) with the version
  that was live there (`live_id`), and the one it goes to (`to_host_id`) with its version there (`deploy_id`).

  Its `state` is `running`, then `done` or `failed`. `stage` is where it is, kept before anything of the stage is done:
  `start_beside`, `stop_writes`, `copy`, `check`, `switch`, `check_public`, `allow_writes`; a failed one is in `undo` until
  the old site saves again. `steps` are the stages begun (`name`, `state`, `started_at`, `seconds`) and `cause` why it
  failed. `data` is what is copied: the Compose project on each host (`from`, `to`) and its `services`. `background` are
  the app's services that no visitor waits for. `copy` is the copy that runs or ran (`id`, `sent`, `received`) and
  `released` whether the version on the new host may start. `saving_off_at` and `saving_on_at` are when the site stopped
  saving and saved again. `old_copy` is what the old host still holds of the data: `kept`, `removing` or `removed`.
  `stopped_by` is who asked for it to end before the site was on the new host. `not_back` says, of a failed one, that
  the old site did not run again within 5 minutes and what of it did not: its maintenance page stays until it runs, or
  until a version a person deploys meanwhile is live. `maintenance_restarts` is how many times its maintenance page
  was started again while it stood in for the site, the last at `maintenance_restarted_at`. `new_copy` is what the new host holds of the data once
  the move failed: `stopping` until that host says its containers stopped, then `stopped` (its volumes are kept). A row
  of an earlier release has none of the fields added since: they are read with `Map.get/2`.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_moves

  @impl true
  def prefix, do: "mov"

  @impl true
  def fields do
    ~w(environment_id from_host_id to_host_id live_id deploy_id started_by state stage stage_at steps cause data background copy
       released saving_off_at saving_on_at finished_at old_copy stopped_by not_back maintenance_restarts maintenance_restarted_at new_copy)a
  end

  @impl true
  def append_only?, do: false
end
