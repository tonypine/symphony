defmodule SymphonyElixir.Infrastructure.Drivers.Driver do
  @moduledoc """
  The behaviour of a driver: the code that talks to one API family (section 3.1 of
  `docs/design/infrastructure.md`). A provider row names its driver (`driver`); `module/1` finds the
  driver's module from that name, out of a closed map: a name the map lacks is an error, never an
  atom made from a row's value.

  - `check/1` checks an account's credential. It takes the account's `credentials` (the provider
    row's credential fields, as the secret store keeps them) and the `provider` row, and answers
    `{:ok, found}` (what the check saw: the `zones` of a Cloudflare token) or
    `{:refused, reason}`, a sentence built from the provider's answer status only, never from the
    request or the credential.
  - `sizes/0`, `resources/1` (an OpenTofu module and its variables) and `user_data/1` (cloud-init)
    answer `{:error, :not_yet}`: OpenTofu and cloud-init come with a later ticket.

  `request/1` is the one way a driver reaches its provider: Req with no retry and a short timeout,
  plus `config :symphony_elixir, infrastructure_drivers: [req_options: ...]` (tests set a `Req.Test`
  plug there, so no test reaches a real provider). Whatever goes wrong on the way (a timeout, a
  refused connection, an answer Req cannot read) is `{:error, {:unreachable, how}}`, `how` a few words of
  it (`gave no answer in 15 seconds`): the exception, which holds the request and its headers, is never
  returned, logged or inspected. A write that ends so may have been done all the same, or be done later.
  """

  @typedoc "What `check/1` is given: the account's credentials and its provider's row."
  @type check_input :: %{credentials: %{optional(String.t()) => String.t()}, provider: map()}

  @typedoc "What `check/1` answers."
  @type check_result :: {:ok, %{optional(:zones) => [String.t()]}} | {:refused, String.t()}

  @doc "Checks an account's credential with its provider."
  @callback check(check_input()) :: check_result()
  @doc "The sizes a host can have at the provider, from its API: not yet."
  @callback sizes() :: {:ok, [map()]} | {:error, :not_yet}
  @doc "The OpenTofu module and its variables for a host or a domain: not yet."
  @callback resources(map()) :: {:ok, map()} | {:error, :not_yet}
  @doc "The cloud-init user-data of a host: not yet."
  @callback user_data(map()) :: {:ok, String.t()} | {:error, :not_yet}

  alias SymphonyElixir.Infrastructure.Drivers.{Cloudflare, Cloudstack, Magalu, None, Tailscale}

  @drivers %{"magalu" => Magalu, "cloudstack" => Cloudstack, "cloudflare" => Cloudflare, "none" => None, "tailscale" => Tailscale}
  @timeout_ms 15_000

  @doc "The driver names a provider row may hold, sorted."
  @spec names() :: [String.t()]
  def names, do: @drivers |> Map.keys() |> Enum.sort()

  @doc "The module of the driver a provider row names."
  @spec module(term()) :: {:ok, module()} | {:error, {:unknown_driver, term()}}
  def module(name) do
    case Map.fetch(@drivers, name) do
      {:ok, module} -> {:ok, module}
      :error -> {:error, {:unknown_driver, name}}
    end
  end

  @doc """
  Sends one request with Req (`options` as `Req.request/1` takes them) and answers its response,
  or `{:error, {:unreachable, how}}` when no answer came back, `how` reading on from the provider's name.
  """
  @spec request(keyword()) :: {:ok, Req.Response.t()} | {:error, {:unreachable, String.t()}}
  def request(options) when is_list(options) do
    configured = :symphony_elixir |> Application.get_env(:infrastructure_drivers, []) |> Keyword.get(:req_options, [])

    [retry: false, receive_timeout: @timeout_ms, connect_options: [timeout: @timeout_ms]]
    |> Keyword.merge(options)
    |> Keyword.merge(configured)
    |> Req.request()
    |> case do
      {:ok, %Req.Response{} = response} -> {:ok, response}
      {:error, exception} -> {:error, {:unreachable, describe_failure(exception)}}
    end
  rescue
    exception -> {:error, {:unreachable, describe_failure(exception)}}
  end

  # From the reason alone: the exception holds the request.
  defp describe_failure(%{reason: :timeout}), do: "gave no answer in #{div(@timeout_ms, 1000)} seconds"
  defp describe_failure(%{reason: :closed}), do: "closed the connection without an answer"
  defp describe_failure(%{reason: :econnrefused}), do: "refused the connection"
  defp describe_failure(%{reason: :nxdomain}), do: "was not found by its name"
  defp describe_failure(%{reason: reason}) when is_atom(reason), do: "could not be reached (#{reason})"
  defp describe_failure(_exception), do: "could not be reached"

  @doc """
  The refusal a driver answers for a response it did not accept, from its status only: `secret`
  names the credential in the provider's words ("API key", "API token").
  """
  @spec refusal(non_neg_integer(), String.t()) :: {:refused, String.t()}
  def refusal(status, secret) when status in [401, 403], do: {:refused, "The #{secret} was refused (#{status})."}
  def refusal(status, _secret), do: {:refused, "The provider answered with an error (#{status})."}

  @doc "The refusal for a `provider` that gave no answer: `how`, as `request/1` says it, when asked to do `asked`."
  @spec unreachable(String.t(), String.t(), String.t()) :: {:refused, String.t()}
  def unreachable(provider, how, asked), do: {:refused, "#{provider} #{how} when asked to #{asked}."}

  @doc "The refusal for an answer whose body is not what the provider's API documents."
  @spec unreadable() :: {:refused, String.t()}
  def unreadable, do: {:refused, "The provider's answer could not be read."}
end
