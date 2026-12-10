defmodule SymphonyElixir.Linear.WebhookAddress do
  @moduledoc """
  Moves Linear's webhook to Symphony's public address (`SymphonyElixir.Infrastructure.Address`):
  every workspace webhook whose URL is Symphony's delivery path (`/api/v1/linear/webhook`) on any
  host gets the same path on the new address, through Linear's API with Symphony's key
  (`webhooks`, then `webhookUpdate`). A webhook already there is left; one pointing elsewhere is
  not Symphony's and is left too.

  It answers `:none` while `linear.webhooks` is off, or when Linear has no webhook of Symphony's;
  `:ok` once each moved; or a sentence saying why Linear refused, which keeps the old address up.
  """

  alias SymphonyElixir.Linear.{Client, Webhook}

  @path "/api/v1/linear/webhook"
  @list "query SymphonyWebhooks { webhooks(first: 100) { nodes { id url } } }"
  @update "mutation SymphonyWebhookMove($id: String!, $url: String!) { webhookUpdate(id: $id, input: {url: $url}) { success } }"

  @doc "The path Linear delivers to."
  @spec path() :: String.t()
  def path, do: @path

  @doc """
  Moves Symphony's Linear webhooks to `base_url` (`https://name`). `opts`: `:graphql`
  (`fn query, variables -> {:ok, body} | {:error, reason} end`, `Client.graphql/2` by default) and
  `:enabled` (whether `linear.webhooks` is on).
  """
  @spec move_to(String.t(), keyword()) :: :ok | :none | {:error, String.t()}
  def move_to(base_url, opts \\ []) when is_binary(base_url) do
    graphql = Keyword.get(opts, :graphql, &Client.graphql/2)
    enabled = Keyword.get_lazy(opts, :enabled, fn -> Webhook.settings().enabled end)
    url = String.trim_trailing(base_url, "/") <> @path

    with true <- enabled,
         {:ok, hooks} <- symphony_hooks(graphql) do
      move_all(hooks, url, graphql)
    else
      false -> :none
      {:error, _sentence} = error -> error
    end
  end

  defp move_all([], _url, _graphql), do: :none

  defp move_all(hooks, url, graphql) do
    hooks
    |> Enum.reject(&(&1["url"] == url))
    |> Enum.reduce_while(:ok, fn hook, :ok -> move(hook, url, graphql) end)
  end

  defp symphony_hooks(graphql) do
    case graphql.(@list, %{}) do
      {:ok, %{"data" => %{"webhooks" => %{"nodes" => nodes}}}} when is_list(nodes) -> {:ok, Enum.filter(nodes, &symphony?/1)}
      {:ok, %{"errors" => [_ | _]}} -> {:error, "Linear didn't list its webhooks: Symphony's API key needs a workspace admin's access."}
      {:ok, _other} -> {:error, "Linear's list of webhooks couldn't be read."}
      {:error, _reason} -> {:error, "Linear couldn't be reached to move its webhook."}
    end
  end

  defp symphony?(%{"url" => url}) when is_binary(url), do: URI.parse(url).path == @path
  defp symphony?(_hook), do: false

  defp move(%{"id" => id}, url, graphql) do
    case graphql.(@update, %{"id" => id, "url" => url}) do
      {:ok, %{"data" => %{"webhookUpdate" => %{"success" => true}}}} -> {:cont, :ok}
      {:ok, _refused} -> {:halt, {:error, "Linear refused to move its webhook: Symphony's API key needs a workspace admin's access."}}
      {:error, _reason} -> {:halt, {:error, "Linear couldn't be reached to move its webhook."}}
    end
  end
end
