defmodule SymphonyElixir.Infrastructure.Pairing do
  @moduledoc """
  How a machine joins with a short code instead of a token. Settings › Infrastructure's Add a
  machine… mints a code under Owned (`mint/1`); the person types it into the agent's setup page on
  the machine, and the agent posts it (`POST /agent/pairing`, never in a URL), with what the machine
  is, to `redeem/3`: the machine is enrolled as one (`SymphonyElixir.Infrastructure.enrol_machine/2`)
  and its agent gets its credential, answered once.

  A code is 8 characters from an alphabet without look-alikes (no 0/O, 1/I/L), shown as `XXXX-XXXX`,
  valid 10 minutes and once. Symphony keeps only its SHA-256, in memory: a restart forgets the codes
  not yet used, and the person mints another. Five wrong codes from one address within 10 minutes
  refuse that address for 10 minutes, whatever it sends. A code is never logged and never in an
  event: the ledger records the mint (`infrastructure.pairing_code_minted`, its owner and expiry) and
  the machine it enrolled (`infrastructure.machine_paired`).
  """

  use GenServer

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{ProviderAccount, Store}
  alias SymphonyElixir.TicketEvents

  # No 0/O, 1/I/L: a person reads the code off one screen and types it on another.
  @alphabet ~c"ABCDEFGHJKMNPQRSTUVWXYZ23456789"
  # The largest multiple of the alphabet's size a byte reaches: a byte at or above it is drawn again,
  # so each character is equally likely.
  @fair_bytes div(256, length(@alphabet)) * length(@alphabet)
  @code_length 8
  @life_seconds 600
  @wrong_codes_allowed 5
  @refusal_seconds 600

  @type refusal :: :expired | :used | :unknown | :too_many_attempts

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options \\ []), do: GenServer.start_link(__MODULE__, :ok, name: Keyword.get(options, :name, __MODULE__))

  @doc """
  Mints a code for `owner_id` (Owned's account: the machine that redeems it is enrolled under it):
  the code as a person reads it (`XXXX-XXXX`) and when it expires. The code is drawn from
  `:crypto.strong_rand_bytes/1`. `opts`: `now`, `server`, `random_bytes` (the byte source, for tests).
  """
  @spec mint(String.t(), keyword()) :: {:ok, %{code: String.t(), expires_at: String.t()}} | {:error, term()}
  def mint(owner_id, opts \\ []) when is_binary(owner_id) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    expires_at = DateTime.add(now, @life_seconds)
    code = draw(Keyword.get(opts, :random_bytes, &:crypto.strong_rand_bytes/1), @code_length, "")

    with :ok <- owner(owner_id),
         {:ok, :ok, _events} <- Store.write(fn -> {:ok, :ok, [minted(owner_id, expires_at, now)]} end) do
      :ok = GenServer.call(server(opts), {:keep, hash(code), owner_id, expires_at})
      {:ok, %{code: shown(code), expires_at: DateTime.to_iso8601(expires_at)}}
    end
  end

  # Characters of the alphabet from the byte source, one per fair byte, as many bytes asked as
  # characters missing, until the code is long enough.
  defp draw(_random_bytes, 0, code), do: code

  defp draw(random_bytes, missing, code) do
    drawn = for <<byte <- random_bytes.(missing)>>, byte < @fair_bytes, into: "", do: <<Enum.at(@alphabet, rem(byte, length(@alphabet)))>>
    draw(random_bytes, missing - byte_size(drawn), code <> drawn)
  end

  @doc """
  Trades `code`, typed on the machine and posted by its agent from `address`, for the machine's
  enrolment: a machine named and described by `machine_facts` (`name`, `agent_version`, and the
  `cpu_cores`, `memory_gb` and `disk_free_gb` it has), and its agent's credential. The code is spent;
  a refused one counts against the address. `opts`: `now`, `server`.
  """
  @spec redeem(String.t(), map(), String.t(), keyword()) ::
          {:ok, %{credential: String.t(), machine_id: String.t()}} | {:error, refusal() | term()}
  def redeem(code, machine_facts, address, opts \\ []) when is_binary(code) and is_map(machine_facts) and is_binary(address) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    with {:ok, owner_id} <- GenServer.call(server(opts), {:claim, hash(normalized(code)), address, now}),
         {:ok, %{host: machine, agent_credential: credential}} <-
           Infrastructure.enrol_machine(owner_id, machine_facts) do
      {:ok, %{credential: credential, machine_id: machine.id}}
    end
  end

  @doc "The code as a person reads it: upper case, its two halves joined by a dash."
  @spec shown(String.t()) :: String.t()
  def shown(code) do
    {first, second} = code |> normalized() |> String.split_at(div(@code_length, 2))
    first <> "-" <> second
  end

  @impl true
  def init(:ok), do: {:ok, %{codes: %{}, wrong: %{}, refused_until: %{}}}

  @impl true
  def handle_call({:keep, hash, owner_id, expires_at}, _from, state) do
    {:reply, :ok, put_in(state, [:codes, hash], %{owner_id: owner_id, expires_at: expires_at, used?: false})}
  end

  def handle_call({:claim, hash, address, now}, _from, state) do
    state = forget_expired(state, now)

    cond do
      refused?(state, address, now) -> {:reply, {:error, :too_many_attempts}, state}
      match?(%{used?: false}, state.codes[hash]) -> claim(state, hash)
      true -> wrong(state, hash, address, now)
    end
  end

  defp claim(state, hash) do
    %{owner_id: owner_id} = code = state.codes[hash]
    {:reply, {:ok, owner_id}, put_in(state, [:codes, hash], %{code | used?: true})}
  end

  defp wrong(state, hash, address, now) do
    reason =
      case state.codes[hash] do
        nil -> :unknown
        %{used?: true, expires_at: expires_at} -> if expired?(expires_at, now), do: :expired, else: :used
      end

    attempts = [now | Map.get(state.wrong, address, [])]
    state = put_in(state, [:wrong, address], attempts)

    state =
      if length(attempts) >= @wrong_codes_allowed,
        do: %{state | refused_until: Map.put(state.refused_until, address, DateTime.add(now, @refusal_seconds)), wrong: Map.delete(state.wrong, address)},
        else: state

    {:reply, {:error, reason}, state}
  end

  # An expired code is kept, spent, for its life again so its redeem reads "expired"; then forgotten.
  # Wrong attempts older than the window are forgotten, and so are refusals that ended.
  defp forget_expired(state, now) do
    codes =
      for {hash, code} <- state.codes, DateTime.diff(now, code.expires_at) < @life_seconds, into: %{} do
        {hash, if(expired?(code.expires_at, now), do: %{code | used?: true}, else: code)}
      end

    wrong =
      for {address, attempts} <- state.wrong,
          recent = Enum.filter(attempts, &(DateTime.diff(now, &1) < @refusal_seconds)),
          recent != [],
          into: %{},
          do: {address, recent}

    refused_until = Map.filter(state.refused_until, fn {_address, until} -> DateTime.compare(now, until) == :lt end)
    %{state | codes: codes, wrong: wrong, refused_until: refused_until}
  end

  defp refused?(state, address, now) do
    case state.refused_until[address] do
      nil -> false
      until -> DateTime.compare(now, until) == :lt
    end
  end

  defp expired?(expires_at, now), do: DateTime.compare(now, expires_at) != :lt

  defp owner(owner_id) do
    if Store.read(fn -> Store.get(ProviderAccount, owner_id) end), do: :ok, else: {:error, {:unknown_owner, owner_id}}
  end

  defp minted(owner_id, expires_at, now) do
    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)
    payload = %{owner_id: owner_id, expires_at: DateTime.to_iso8601(expires_at)}
    {:ok, event} = TicketEvents.build(repo_key, issue_id, "infrastructure.pairing_code_minted", payload, at: now)
    event
  end

  defp normalized(code), do: code |> String.upcase() |> String.replace(~r/[^A-Z0-9]/, "")

  defp hash(code), do: :crypto.hash(:sha256, code)

  defp server(opts), do: Keyword.get(opts, :server, __MODULE__)
end
