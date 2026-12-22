defmodule SymphonyElixir.Infrastructure.VmCheck do
  @moduledoc """
  How a new host VM stands with the checks it passes before it takes any work: a desktop test that opens, clicks and
  pictures an app on macOS, a container on Linux, and no way in over the network on both. Its agent runs them after its
  first start as a host and reports `vm_check`; a host that reports none has none to pass, such as a VM made before them.
  """

  @states ~w(running passed failed)

  @typedoc "A host's `vm_check`, as its `last_report` keeps it: `state`, and the check that fails (`failed`), in a person's words."
  @type t :: %{String.t() => String.t()}

  @doc "The `vm_check` of a host's report; nil for none or one that does not read."
  @spec read_report(term()) :: t() | nil
  def read_report(%{} = said) do
    case {said["state"] || said[:state], said["failed"] || said[:failed]} do
      {"failed", failed} when is_binary(failed) and failed != "" -> %{"state" => "failed", "failed" => failed}
      {"failed", _unnamed} -> %{"state" => "failed", "failed" => "The VM did not say which"}
      {state, _failed} when state in @states -> %{"state" => state}
      _other -> nil
    end
  end

  def read_report(_none), do: nil

  @doc "The status a person reads for a host whose checks have not passed; nil for any other."
  @spec status(map()) :: String.t() | nil
  def status(%{last_report: %{"vm_check" => %{"state" => "running"}}}), do: "Checking VM"
  def status(%{last_report: %{"vm_check" => %{"state" => "failed", "failed" => failed}}}), do: "Check failed: " <> failed
  def status(_host), do: nil

  @doc "Why no work goes to `host`, in a sentence; nil when its checks passed or it has none."
  @spec refusal(map()) :: String.t() | nil
  def refusal(%{last_report: %{"vm_check" => %{"state" => "running"}}} = host), do: "#{host.name} is a new VM being checked: it takes work once its checks pass."

  def refusal(%{last_report: %{"vm_check" => %{"state" => "failed", "failed" => failed}}} = host),
    do: "#{host.name} failed a new VM's checks: #{failed}. They run again every few minutes."

  def refusal(_host), do: nil
end
