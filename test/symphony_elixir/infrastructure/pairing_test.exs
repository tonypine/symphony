defmodule SymphonyElixir.Infrastructure.PairingTest do
  # A machine joins with a short code (SymphonyElixir.Infrastructure.Pairing): 8 characters shown
  # XXXX-XXXX, 10 minutes, once, and five wrong codes refuse the address that sent them.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{Host, Pairing, Store}

  @now ~U[2026-12-08 12:00:00Z]
  @facts %{"name" => "tony-pc", "agent_version" => "0.4.0", "cpu_cores" => 16, "memory_gb" => 32, "disk_free_gb" => 400}

  setup do
    server = start_supervised!({Pairing, name: :"pairing_#{System.unique_integer([:positive])}"})
    %{opts: [server: server, now: @now], server: server}
  end

  defp later(seconds), do: DateTime.add(@now, seconds)

  test "a code is XXXX-XXXX without look-alikes, and its mint is on the ledger without it", %{opts: opts} do
    assert {:ok, %{code: code, expires_at: expires_at}} = Pairing.mint("pac_owned", opts)
    assert code =~ ~r/^[A-HJKMNP-Z2-9]{4}-[A-HJKMNP-Z2-9]{4}$/
    assert expires_at == "2026-12-08T12:10:00Z"

    [minted] = Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.pairing_code_minted"))
    assert minted.payload == %{owner_id: "pac_owned", expires_at: expires_at}
    refute inspect(Infrastructure.events()) =~ code
  end

  test "a code is drawn from the strong byte source, an unfair byte drawn again", %{opts: opts} do
    test = self()
    # 248 and above would favour the alphabet's first characters: they are skipped, then asked again.
    bytes = [<<0, 30, 31, 248, 255, 61, 62, 247>>, <<7, 1>>]
    {:ok, source} = Agent.start_link(fn -> bytes end)

    random_bytes = fn count ->
      send(test, {:asked, count})
      Agent.get_and_update(source, fn [next | rest] -> {binary_part(next, 0, count), rest} end)
    end

    assert {:ok, %{code: "A9A9-A9HB"}} = Pairing.mint("pac_owned", [random_bytes: random_bytes] ++ opts)
    assert_received {:asked, 8}
    assert_received {:asked, 2}

    # Left to itself, it reads :crypto's strong source: codes do not repeat.
    codes = for _mint <- 1..50, do: elem(Pairing.mint("pac_owned", opts), 1).code
    assert length(Enum.uniq(codes)) == 50
  end

  test "a code redeems once for a machine and its credential, typed in any case and without its dash", %{opts: opts} do
    {:ok, %{code: code}} = Pairing.mint("pac_owned", opts)
    typed = code |> String.downcase() |> String.replace("-", "")

    assert {:ok, %{credential: credential, machine_id: machine_id}} = Pairing.redeem(typed, @facts, "100.64.0.2", opts)
    machine = Store.read(fn -> Store.get(Host, machine_id) end)
    assert %{kind: "machine", name: "tony-pc", provider_account_id: "pac_owned", agent_version: "0.4.0"} = machine
    assert machine.last_report == %{"vcpu" => 16, "ram_gb" => 32, "disk_free_gb" => 400}
    assert {:ok, %{id: ^machine_id}} = Infrastructure.authenticate_agent(credential)
    assert "infrastructure.machine_paired" in Enum.map(Infrastructure.events(), & &1.type)

    assert Pairing.redeem(code, @facts, "100.64.0.2", opts) == {:error, :used}
  end

  test "a code is refused after 10 minutes", %{opts: opts} do
    {:ok, %{code: code}} = Pairing.mint("pac_owned", opts)
    assert Pairing.redeem(code, @facts, "100.64.0.2", Keyword.put(opts, :now, later(600))) == {:error, :expired}

    # Long after, it is forgotten.
    assert Pairing.redeem(code, @facts, "100.64.0.3", Keyword.put(opts, :now, later(1_300))) == {:error, :unknown}
  end

  test "the sixth wrong code from one address is refused, even a good one; others still pair", %{opts: opts} do
    {:ok, %{code: code}} = Pairing.mint("pac_owned", opts)

    for _attempt <- 1..5, do: assert(Pairing.redeem("AAAA-AAAA", @facts, "100.64.0.9", opts) == {:error, :unknown})
    assert Pairing.redeem(code, @facts, "100.64.0.9", opts) == {:error, :too_many_attempts}

    # Another address pairs; the refused one is let back after 10 minutes.
    assert {:ok, _paired} = Pairing.redeem(code, @facts, "100.64.0.10", opts)
    {:ok, %{code: other}} = Pairing.mint("pac_owned", Keyword.put(opts, :now, later(601)))
    assert {:ok, _paired} = Pairing.redeem(other, @facts, "100.64.0.9", Keyword.put(opts, :now, later(601)))
  end

  test "wrong codes spread over more than 10 minutes do not add up", %{opts: opts} do
    for attempt <- 1..4, do: Pairing.redeem("AAAA-AAAA", @facts, "100.64.0.9", Keyword.put(opts, :now, later(attempt)))
    {:ok, %{code: code}} = Pairing.mint("pac_owned", Keyword.put(opts, :now, later(650)))
    assert Pairing.redeem("AAAA-AAAA", @facts, "100.64.0.9", Keyword.put(opts, :now, later(700))) == {:error, :unknown}
    assert {:ok, _paired} = Pairing.redeem(code, @facts, "100.64.0.9", Keyword.put(opts, :now, later(701)))
  end

  test "a refusal and wrong codes are forgotten once their window passed, so no address is kept for ever", %{opts: opts, server: server} do
    for _attempt <- 1..5, do: Pairing.redeem("AAAA-AAAA", @facts, "100.64.0.9", opts)
    Pairing.redeem("AAAA-AAAA", @facts, "100.64.0.11", opts)
    assert %{refused_until: %{"100.64.0.9" => _until}, wrong: %{"100.64.0.11" => _attempts}} = :sys.get_state(server)

    Pairing.redeem("AAAA-AAAA", @facts, "100.64.0.12", Keyword.put(opts, :now, later(601)))
    assert %{refused_until: refused, wrong: wrong} = :sys.get_state(server)
    assert refused == %{}
    assert Map.keys(wrong) == ["100.64.0.12"]
  end

  test "a code is minted only for a known account", %{opts: opts} do
    assert Pairing.mint("pac_none", opts) == {:error, {:unknown_owner, "pac_none"}}
  end

  test "a machine with no name is refused, and the code is spent", %{opts: opts} do
    {:ok, %{code: code}} = Pairing.mint("pac_owned", opts)
    assert {:error, _reason} = Pairing.redeem(code, Map.delete(@facts, "name"), "100.64.0.2", opts)
    assert Pairing.redeem(code, @facts, "100.64.0.2", opts) == {:error, :used}
  end

  test "the code as a person reads it" do
    assert Pairing.shown("abcd efgh") == "ABCD-EFGH"
  end

  test "Infrastructure mints and pairs through the running server" do
    {:ok, %{code: code}} = Infrastructure.mint_pairing_code("pac_owned")
    assert {:ok, %{machine_id: "hst_" <> _id}} = Infrastructure.pair_machine(code, @facts, "100.64.0.77")
  end
end
