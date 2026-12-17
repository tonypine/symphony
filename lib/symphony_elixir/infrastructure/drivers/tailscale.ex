defmodule SymphonyElixir.Infrastructure.Drivers.Tailscale do
  @moduledoc """
  The driver of Tailscale, the network provider: the tailnet a host joins so its agent reaches
  Symphony's agent channel without anything public. Its account holds an OAuth client
  (`oauth_client_id`, `oauth_client_secret`) made in the tailnet's admin console with the
  `auth_keys` scope and the tag `#{"tag:symphony-host"}`.

  The check trades the client for an access token (`POST <api_url>/api/v2/oauth/token`, client
  credentials): 200 with a token accepts it, 400, 401 or 403 refuses it. `auth_key/1` mints the key
  one enrolment joins with (`POST <api_url>/api/v2/tailnet/-/keys`): single use, pre-authorized,
  tagged, expiring with the enrolment token. The API's address is the provider row's `api_url`,
  `https://api.tailscale.com` when the row has none.
  """

  @behaviour SymphonyElixir.Infrastructure.Drivers.Driver

  alias SymphonyElixir.Infrastructure.Drivers.Driver

  @api_url "https://api.tailscale.com"
  @tag "tag:symphony-host"

  @doc "The tag every host's key carries: the tailnet's policy grants it what a host may reach."
  @spec tag() :: String.t()
  def tag, do: @tag

  @impl true
  def check(%{credentials: credentials, provider: provider}) do
    case access_token(credentials, provider) do
      {:ok, _token} -> {:ok, %{}}
      refused -> refused
    end
  end

  @doc """
  Mints an auth key for one machine: single use, pre-authorized, tagged `#{@tag}`, valid for
  `seconds`. Answers the key, or the refusal a check would give.
  """
  @spec auth_key(%{credentials: map(), provider: map(), seconds: pos_integer()}) ::
          {:ok, String.t()} | {:refused, String.t()}
  def auth_key(%{credentials: credentials, provider: provider, seconds: seconds}) do
    with {:ok, token} <- access_token(credentials, provider) do
      create = %{"reusable" => false, "ephemeral" => false, "preauthorized" => true, "tags" => [@tag]}
      capabilities = %{"devices" => %{"create" => create}}
      body = %{"capabilities" => capabilities, "expirySeconds" => seconds, "description" => "symphony enrolment"}

      case Driver.request(method: :post, url: api_url(provider) <> "/api/v2/tailnet/-/keys", auth: {:bearer, token}, json: body) do
        {:ok, %{status: 200, body: %{"key" => key}}} when is_binary(key) and key != "" -> {:ok, key}
        {:ok, %{status: 200}} -> Driver.unreadable()
        {:ok, %{status: status}} -> Driver.refusal(status, "OAuth client")
        {:error, {:unreachable, how}} -> Driver.unreachable("Tailscale", how, "make an auth key")
      end
    end
  end

  defp access_token(credentials, provider) do
    form = [grant_type: "client_credentials", client_id: Map.get(credentials, "oauth_client_id", ""), client_secret: Map.get(credentials, "oauth_client_secret", "")]

    case Driver.request(method: :post, url: api_url(provider) <> "/api/v2/oauth/token", form: form) do
      {:ok, %{status: 200, body: %{"access_token" => token}}} when is_binary(token) and token != "" -> {:ok, token}
      {:ok, %{status: 200}} -> Driver.unreadable()
      {:ok, %{status: 400}} -> Driver.refusal(401, "OAuth client")
      {:ok, %{status: status}} -> Driver.refusal(status, "OAuth client")
      {:error, {:unreachable, how}} -> Driver.unreachable("Tailscale", how, "check the OAuth client")
    end
  end

  defp api_url(provider), do: Map.get(provider, :api_url) || @api_url

  @impl true
  def sizes, do: {:error, :not_yet}

  @impl true
  def resources(_network), do: {:error, :not_yet}

  @impl true
  def user_data(_host), do: {:error, :not_yet}
end
