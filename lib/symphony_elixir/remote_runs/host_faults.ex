defmodule SymphonyElixir.RemoteRuns.HostFaults do
  @moduledoc """
  What a QA run's host could not give its products (`SymphonyElixir.Runner.UiTools.faults/1`, in
  the run's `run.finished`), as the block it makes of a pass that ended without a result: the
  fields `SymphonyElixir.QaVerification` merges into the blocked outcome, so the self-heal lane
  (`SymphonyElixir.SelfHeal`) takes it as it takes a block of the Mac's own QA tools.

    * A missing grant or secret is a person's (`needs_person`, `{:qa_host_grant, grant, product,
      detail}` or `{:qa_host_secrets, secrets, product}`), named, and asked once: no fix ticket.
    * An app that built but did not start is the project's own environment (`{:qa_host_app_failed,
      product, detail}`, the `dev_server` component, fixed in its repo), its log in the detail.
    * The change's own code that did not build (a `build` fault: a `prepare` step or an
      `app.builds` entry exited non-zero) is the change's: `build_failure/1` reads it, and
      `SymphonyElixir.QaVerification` sends the change to Rework with the build's output, as a
      failed QA pre-build on the Mac does, and an epic review files it as a follow-up of the epic
      (`SymphonyElixir.RemoteRuns.QaPass.review_epic/3`). It is never a block, so self-heal never
      sees it and never files a fix ticket for it: `block/1` leaves it out.
    * The adapter's environment, the app services the host did not start and what the host never
      gives are Symphony's (`{:qa_host_fault, kind, product, detail}`, the `qa_environment`
      component).

    * A place a check starts from that Symphony could not put the app on (a `place` fault, the detail naming
      what was expected and what showed): Symphony's. A pass that failed on a place the change reaches keeps its verdict.

    * A port the app's server needs, held on the host by a process Symphony could not stop (a
      `port` fault, `{:qa_host_fault, "port", product, detail}`, the detail naming the port and the
      process): Symphony's, and the cause of whatever else failed after it (an adapter that never
      saw its app, an app that did not start), so it leads `SymphonyElixir.QaVerification`'s block.

    * An app the pass started that still runs on the host once the pass closed (a `not_closed`
      fault; one no one checked is a note on the ticket and no fault): Symphony's. It is noted on the ticket as the pass ends whatever its verdict, which it
      does not change, and is a block's cause only when nothing else is.

  When a pass met several, the one a person must clear comes first, then a held port, then the
  app's, and an app left running last.
  """

  @order %{"grant" => 0, "secret" => 0, "port" => 1, "app" => 2, "not_closed" => 3}

  @typedoc "One fault as the run reported it: `kind`, `product`, `detail`; for a grant `grant`, for missing secrets `secrets`."
  @type fault :: map()

  @doc "The block `faults` other than a `build` make (`reason`, `cause`, `needs_person`), or nil when there are none."
  @spec block([fault()] | nil) :: map() | nil
  def block(faults) do
    faults
    |> List.wrap()
    |> Enum.map(&read/1)
    |> Enum.reject(&(is_nil(&1.detail) or &1.kind == "build"))
    |> Enum.sort_by(&Map.get(@order, &1.kind, 2))
    |> case do
      [] -> nil
      [first | _rest] -> fault_block(first)
    end
  end

  @typedoc "A build of the change's own code that failed on the host."
  @type build_failure :: %{
          product: String.t(),
          command: String.t() | nil,
          exit_status: non_neg_integer() | nil,
          output: String.t()
        }

  @doc """
  The build of the change's own code that failed on the host, from `faults`: the first `build`
  fault's `product`, `command`, `exit_status` and `output`, or nil when no build failed.
  """
  @spec build_failure([fault()] | nil) :: build_failure() | nil
  def build_failure(faults) do
    Enum.find_value(List.wrap(faults), fn fault ->
      if field(fault, :kind) == "build" do
        %{
          product: field(fault, :product) || "the app",
          command: field(fault, :command),
          exit_status: field(fault, :exit_status),
          output: field(fault, :output) || ""
        }
      end
    end)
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

  defp fault_block(%{kind: "port"} = fault) do
    reason = "a port on the QA host was still held, so #{fault.product}'s app environment could not start: #{fault.detail}"
    %{reason: reason, cause: {:qa_host_fault, "port", fault.product, fault.detail}, needs_person: false}
  end

  defp fault_block(%{kind: "place"} = fault) do
    reason = "Symphony could not put #{fault.product} on the place a QA check starts from: #{fault.detail}"
    %{reason: reason, cause: {:qa_host_fault, "place", fault.product, fault.detail}, needs_person: false}
  end

  defp fault_block(%{kind: "not_closed"} = fault) do
    reason = "an app the QA pass started on its host is still running (#{fault.product}): #{fault.detail}"
    %{reason: reason, cause: {:qa_host_fault, "not_closed", fault.product, fault.detail}, needs_person: false}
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
