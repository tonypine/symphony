defmodule SymphonyElixir.Infrastructure.TicketVmSettingsTest do
  # What a Mac's ticket VMs are made with (SymphonyElixir.Infrastructure.TicketVmSettings), and a change of it.
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.TicketVmSettings

  # A 12 core, 32 GB Mac.
  @mac %{cpu: 12, memory_mb: 32_768}
  @default %TicketVmSettings{cpu: 6, memory_mb: 8192}

  defp host(cores, memory_gb, more \\ %{}), do: Map.merge(%{last_report: %{"vcpu" => cores, "ram_gb" => memory_gb}}, more)

  # The numbers the agent works out by itself (`ticketVMSize` in host_agent/cmd/symphony-agent/ticketvm.go).
  test "a Mac nobody set them on takes half its cores and half the memory it has beside 8 GB, within bounds" do
    macs = [{12, 32, 6, 8192}, {8, 16, 4, 4096}, {8, 18, 4, 5120}, {2, 8, 2, 4096}, {24, 128, 6, 8192}]

    for {cores, memory_gb, cpu, memory_mb} <- macs do
      assert TicketVmSettings.of(host(cores, memory_gb)) == %TicketVmSettings{cpu: cpu, memory_mb: memory_mb}
    end

    assert TicketVmSettings.fields() == [:cpu, :memory_mb]
    assert TicketVmSettings.mac(host(12, 32)) == @mac
  end

  test "one that has not said what it has has none, unless a person set them" do
    for said <- [%{}, %{last_report: nil}, host(0, 32), host(8, 0), host(nil, nil)] do
      assert TicketVmSettings.of(said) == nil
    end

    stored = %{"cpu" => 4, "memory_mb" => 12_288}
    assert TicketVmSettings.of(%{ticket_vm: stored}) == %TicketVmSettings{cpu: 4, memory_mb: 12_288}
    assert TicketVmSettings.to_map(TicketVmSettings.of(host(12, 32, %{ticket_vm: stored}))) == stored
  end

  test "a change takes the ones it names and keeps the rest" do
    assert TicketVmSettings.change(@default, %{"cpu" => 12}, @mac, 2) == {:ok, %TicketVmSettings{cpu: 12, memory_mb: 8192}}
    assert TicketVmSettings.change(@default, %{"memory_mb" => 14_336, "disk_gb" => 9}, @mac, 2) == {:ok, %TicketVmSettings{cpu: 6, memory_mb: 14_336}}
    assert TicketVmSettings.change(@default, %{"memory_mb" => 28_672}, @mac, 1) == {:ok, %TicketVmSettings{cpu: 6, memory_mb: 28_672}}
  end

  test "a change that does not fit the Mac is refused, each in words" do
    refused = fn params, tickets ->
      {:error, sentences} = TicketVmSettings.change(@default, params, @mac, tickets)
      sentences
    end

    assert refused.(%{"cpu" => 0, "memory_mb" => "8"}, 1) == ["Cores must be a whole number above zero.", "Memory must be a whole number above zero."]

    assert refused.(%{"cpu" => 13, "memory_mb" => 2048}, 1) ==
             ["A ticket VM can't have more cores than this Mac: it has 12.", "A ticket VM needs 4 GB of memory at least."]

    assert refused.(%{"memory_mb" => 28_673}, 1) == ["A ticket VM can have 28 GB of memory at most: the Mac keeps 4 GB of its 32 GB."]

    assert refused.(%{"memory_mb" => 16_384}, 2) ==
             ["Two ticket VMs at once would take 32 GB of memory, and the Mac can give 28 GB: lower their memory, or run one at a time."]

    assert TicketVmSettings.check_at_once(@default, %{cpu: 4, memory_mb: 2048}, 1) == :ok
  end
end
