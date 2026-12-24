defmodule SymphonyElixir.Infrastructure.Host do
  @moduledoc """
  A machine the agent runs on (table `hosts`): its `name`, the `provider_account_id` it lives under,
  who created it (`created_by`: `symphony` or `person`), its `region`, `size_id`, `ingress_mode` and
  `public_ip`, the provider's resource ids, the secret of its OpenTofu state, when it enrolled, the
  agent's credential (`agent_credential_id`, and its SHA-256 as `agent_credential_hash`: never the
  credential) and version, the SHA-256 of the agent's program and the architecture it was built for
  (`agent_digest`, `agent_arch`, as its last report said), the update of the agent to the build
  Symphony serves while one is in flight or backing off (`agent_update`;
  `SymphonyElixir.Infrastructure.AgentUpdate`), and its last report. Its `kind` is `host` (runs and environments go to
  it) or `machine` (a physical machine whose agent owns host VMs: the hosts whose `machine_id` names
  it), and `recovery` is the step Symphony took for a silent host VM, until it reports again
  (`SymphonyElixir.Infrastructure.HostVm`). `silent_at` is when Symphony found it silent past
  Placement's window (`SymphonyElixir.Infrastructure.record_silent_hosts/1`), until it reports again. A host VM keeps its name on its machine (`vm_name`), its size (`vm_size`:
  `cpu_cores`, `memory_gb`, `disk_gb`) and, while a change waits or is applied, `vm_size_change`
  (`wanted`, `by`, `at`, `sent_at` once sent, `failed` with the reason when it failed), its fixed address on its
  machine's network (`vm_address`; nil for a machine's first VM, whose address is the network's own, and for a Mac's, which
  gets one when it starts), how much work it takes (`vm_limits`, `SymphonyElixir.Infrastructure.VmLimits`; nil while nobody
  set it), `vm_making_at`, when its machine last said it was making it, and, while a person has it stopped, `stopped_by` (`by`, `why`, `at`). A machine keeps its first
  VM's size and change too, as `vm_settings` and `vm_settings_change`, where the version before reads them
  (`SymphonyElixir.Infrastructure.VmRecordsMigration`). A host whose
  agent declined a run's start permanently keeps `start_refusal` (`reason`, the `runner_tree` and
  `agent_started_at` it holds for, the `run_id` declined, `at`; `SymphonyElixir.Infrastructure.run_start_refusal/1`). A host knows no repository: the repositories on a
  host are a query over environments (`SymphonyElixir.Infrastructure.repositories_on_host/1`). A
  machine's `heard_since` is since when its reports came without a gap (`SymphonyElixir.Infrastructure.HostVm.heard/2`),
  and its `hardware_id` the hardware it is, as its agent says: the same after it is paired again. A
  machine Symphony enrolled itself (its own Mac) keeps the hardware it runs on (`machine_identity`),
  so enrolling it again finds it rather than making a second one. `reached_at` is the name and port
  its agent's command stream last connected at (`SymphonyElixir.Infrastructure.Address`), kept across
  restarts so a switch of Symphony's address moves a host offline since. `operator_access_token_id` is
  the enrolment token of the script a Mac's host VM was last provisioned with, until an agent enrols
  with it, and `operator_access_minted_at` is when that script was minted: the SSH access an agent that
  started before then reports is of a VM being replaced. `tunnel` is the Cloudflare tunnel its environments are
  reached through (`id`, `account_id` and the `domain_provider_account_id` it is of), whose connector the host runs, and
  `unanswered_write_at` when a write to Cloudflare for it last got no answer (`SymphonyElixir.Infrastructure.HostTunnel`).
  A machine whose first VM a person deleted keeps when (`first_vm_deleted_at`), so no one makes it again. A Mac keeps what
  its job VM and its ticket VMs are made with (`job_vm`, `ticket_vm`), and which of those VMs a person asked to delete
  (`macos_vm_deletes`, by name: `SymphonyElixir.Infrastructure.MacosVms`).
  A host VM being replaced keeps `vm_replace`, its replace's stage (`SymphonyElixir.Infrastructure.HostVmReplace`).
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_hosts

  @impl true
  def prefix, do: "hst"

  @impl true
  def fields,
    do:
      ~w(name provider_account_id created_by region size_id ingress_mode public_ip provider_resource_ids opentofu_state_secret_id enrolled_at agent_credential_id agent_credential_hash agent_version agent_digest agent_arch agent_update last_reported_at last_report kind machine_id recovery vm_settings vm_settings_change vm_name vm_size vm_size_change vm_address vm_limits job_vm stopped_by vm_making vm_making_at vm_made first_vm_deleted_at ticket_vm macos_vm_deletes heard_since hardware_id start_refusal machine_identity silent_at usage_clock_offset reached_at operator_access_token_id operator_access_minted_at tunnel unanswered_write_at vm_replace)a

  @impl true
  def append_only?, do: false
end
