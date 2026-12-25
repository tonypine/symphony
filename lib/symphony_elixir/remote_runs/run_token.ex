defmodule SymphonyElixir.RemoteRuns.RunToken do
  @moduledoc """
  The bearer token one remote run reports and asks with (`SymphonyElixirWeb.Plugs.RunCredential`):
  minted when Symphony dispatches the run, revoked when it ends. Symphony keeps only the SHA-256
  digest of the token (`SymphonyElixir.RunStore.put_run_token_digest/2`); the token itself is
  returned once by `mint/1`, goes into the run spec's environment and is never stored or logged.
  """

  alias SymphonyElixir.RunStore

  @token_bytes 32

  @doc "Mints the token of `run_id`, replacing an earlier one, and returns it with its digest."
  @spec mint(String.t()) :: {String.t(), String.t()}
  def mint(run_id) when is_binary(run_id) do
    token = "srt_" <> Base.url_encode64(:crypto.strong_rand_bytes(@token_bytes), padding: false)
    digest = digest(token)
    :ok = RunStore.put_run_token_digest(run_id, digest)
    {token, digest}
  end

  @doc """
  `:ok` when `token` is the live token of `run_id`; `:error` for any other, a revoked one included;
  `:unread` when the store cannot say, which refuses no token.
  """
  @spec verify(String.t(), term()) :: :ok | :error | :unread
  def verify(run_id, token) when is_binary(run_id) and is_binary(token) do
    case RunStore.get_run_token_digest(run_id) do
      stored when is_binary(stored) -> if Plug.Crypto.secure_compare(stored, digest(token)), do: :ok, else: :error
      nil -> :error
      {:error, _reason} -> :unread
    end
  end

  def verify(_run_id, _token), do: :error

  @doc "Revokes the token of `run_id`: every later request with it is refused."
  @spec revoke(String.t()) :: :ok
  def revoke(run_id) when is_binary(run_id) do
    :ok = RunStore.delete_run_token_digest(run_id)
  end

  defp digest(token), do: :sha256 |> :crypto.hash(token) |> Base.encode16(case: :lower)
end
