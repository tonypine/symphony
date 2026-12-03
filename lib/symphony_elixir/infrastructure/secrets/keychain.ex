defmodule SymphonyElixir.Infrastructure.Secrets.Keychain do
  @moduledoc """
  The secret store's key in the macOS Keychain, as a generic password (service
  `Symphony infrastructure secrets`, account `symphony`) holding the key in hex. The first
  read finds none (`security` exits 44) and adds a new random key.

  The `security` command runs through `runner:` (`fn command, args -> {output, status} end`), so a
  test drives it without the Keychain. A failure names the step and `security`'s exit status, never
  its output.
  """

  @behaviour SymphonyElixir.Infrastructure.Secrets.KeySource

  @service "Symphony infrastructure secrets"
  @account "symphony"
  @item_not_found 44

  @impl true
  def fetch_key(opts) do
    runner = Keyword.get(opts, :runner, &System.cmd/2)
    service = Keyword.get(opts, :service, @service)

    case runner.("security", ["find-generic-password", "-s", service, "-a", @account, "-w"]) do
      {output, 0} -> decode(output)
      {_output, @item_not_found} -> add(runner, service)
      {_output, status} -> {:error, {:keychain_read_failed, status}}
    end
  end

  defp add(runner, service) do
    key = :crypto.strong_rand_bytes(32)

    case runner.("security", ["add-generic-password", "-s", service, "-a", @account, "-w", Base.encode16(key, case: :lower)]) do
      {_output, 0} -> {:ok, key}
      {_output, status} -> {:error, {:keychain_write_failed, status}}
    end
  end

  defp decode(output) do
    case output |> String.trim() |> Base.decode16(case: :mixed) do
      {:ok, <<_::256>> = key} -> {:ok, key}
      _other -> {:error, :keychain_key_invalid}
    end
  end
end
