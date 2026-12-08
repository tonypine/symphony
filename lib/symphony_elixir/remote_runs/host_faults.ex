defmodule SymphonyElixir.RemoteRuns.HostFaults do
  @moduledoc """
  What a QA run's host could not give its products (`SymphonyElixir.Runner.UiTools.faults/1`, in
  the run's `run.finished`), as the block it makes of a pass that ended without a result: the
  fields `SymphonyElixir.QaVerification` merges into the blocked outcome, so the self-heal lane
  (`SymphonyElixir.SelfHeal`) takes it as it takes a block of the Mac's own QA tools.

    * A missing grant or secret is a person's (`needs_person`, `{:qa_host_grant, grant, product,
      detail}` or `{:qa_host_secrets, secrets, product}`), named, and asked once: no fix ticket.
    * An app that did not build or start is the project's own (`{:qa_host_app_failed, product,
      detail}`, the `dev_server` component, fixed in its repo), its log in the detail.
    * The adapter's environment, the app services the host did not start and what the host never
      gives are Symphony's (`{:qa_host_fault, kind, product, detail}`, the `qa_environment`
      component).

  When a pass met several, the one a person must clear comes first, then the app's.
  """

  @order %{"grant" => 0, "secret" => 0, "app" => 1}

  @typedoc "One fault as the run reported it: `kind`, `product`, `detail`; for a grant `grant`, for missing secrets `secrets`."
  @type fault :: map()

  @doc "The block `faults` make (`reason`, `cause`, `needs_person`), or nil when there are none."
  @spec block([fault()] | nil) :: map() | nil
  def block(faults) do
    faults
    |> List.wrap()
    |> Enum.map(&read/1)
    |> Enum.reject(&is_nil(&1.detail))
    |> Enum.sort_by(&Map.get(@order, &1.kind, 2))
    |> case do
      [] -> nil
      [first | _rest] -> fault_block(first)
    end
  end

  defp read(fault) do
    product = field(fault, :product) || "the app"
    named = %{grant: field(fault, :grant), secrets: field(fault, :secrets)}
    Map.merge(%{kind: field(fault, :kind), product: product, detail: field(fault, :detail)}, named)
  end

  defp fault_block(%{kind: "grant", grant: grant} = fault) when is_binary(grant) do
    reason = "the QA host lacks the #{grant} grant #{fault.product} needs: #{fault.detail}"
    %{reason: reason, cause: {:qa_host_grant, grant, fault.product, fault.detail}, needs_person: true}
  end

  defp fault_block(%{kind: "secret", secrets: [_ | _] = secrets} = fault) do
    reason = "the QA run holds no value for the secrets #{Enum.join(secrets, ", ")} that #{fault.product} needs"
    %{reason: reason, cause: {:qa_host_secrets, secrets, fault.product}, needs_person: true}
  end

  defp fault_block(%{kind: "app"} = fault) do
    reason = "the app #{fault.product} did not build or start on the QA host: #{fault.detail}"
    %{reason: reason, cause: {:qa_host_app_failed, fault.product, fault.detail}, needs_person: false}
  end

  defp fault_block(fault) do
    kind = fault.kind || "host"
    reason = "the QA host could not give #{fault.product} what it needs (#{kind}): #{fault.detail}"
    %{reason: reason, cause: {:qa_host_fault, kind, fault.product, fault.detail}, needs_person: false}
  end

  defp field(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))
end
