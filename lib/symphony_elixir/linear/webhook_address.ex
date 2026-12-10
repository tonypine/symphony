defmodule SymphonyElixir.Linear.WebhookAddress do
  @moduledoc """
  Moves Linear's webhook to Symphony's public address (`SymphonyElixir.Infrastructure.Address`):
  each workspace webhook that is this Symphony's gets Symphony's delivery path
  (`/api/v1/linear/webhook`) on the new address, through Linear's API with Symphony's key
  (`webhooks`, then `webhookUpdate`). A webhook is Symphony's when its URL is that path at one of
  Symphony's own addresses (`own`, `https://name[:port]`), or when Symphony moved it before (its id
  among `ids`). Every other webhook in the workspace (another Symphony's, a person's) is left.

  It answers `:none` while `linear.webhooks` is off, or when Linear has no webhook of Symphony's;
  `{:ok, ids}` once each moved, with their ids, which the address keeps for the next move; or a
  sentence saying why Linear refused, which keeps the old address up.
  """

  alias SymphonyElixir.Linear.{Client, Webhook}

  @path "/api/v1/linear/webhook"
  @list "query SymphonyWebhooks { webhooks(first: 100) { nodes { id url } } }"
  @update "mutation SymphonyWebhookMove($id: String!, $url: String!) { webhookUpdate(id: $id, input: {url: $url}) { success } }"

  @doc "The path Linear delivers to."
  @spec path() :: String.t()
  def path, do: @path

  @doc """
  Moves Symphony's Linear webhooks to `base_url` (`https://name`). `opts`: `:own` (Symphony's
  addresses, `https://name[:port]`), `:ids` (the webhooks it moved before), `:graphql` (`fn query,
  variables -> {:ok, body} | {:error, reason} end`, `Client.graphql/2` by default) and `:enabled`
  (whether `linear.webhooks` is on).
  """
  @spec move_to(String.t(), keyword()) :: {:ok, [String.t()]} | :none | {:error, String.t()}
  def move_to(base_url, opts \\ []) when is_binary(base_url) do
    graphql = Keyword.get(opts, :graphql, &Client.graphql/2)
    enabled = Keyword.get_lazy(opts, :enabled, fn -> Webhook.settings().enabled end)
    url = String.trim_trailing(base_url, "/") <> @path
    own = Enum.map([base_url | Keyword.get(opts, :own, [])], &(String.trim_trailing(&1, "/") <> @path))
    ids = Keyword.get(opts, :ids, [])

    with true <- enabled,
         {:ok, hooks} <- symphony_hooks(graphql, own, ids) do
      move_all(hooks, url, graphql)
    else
      false -> :none
      {:error, _sentence} = error -> error
    end
  end

  defp move_all([], _url, _graphql), do: :none

  defp move_all(hooks, url, graphql) do
    moved =
      hooks
      |> Enum.reject(&(&1["url"] == url))
      |> Enum.reduce_while(:ok, fn hook, :ok -> move(hook, url, graphql) end)

    with :ok <- moved, do: {:ok, Enum.map(hooks, & &1["id"])}
  end

  defp symphony_hooks(graphql, own, ids) do
    case graphql.(@list, %{}) do
      {:ok, %{"data" => %{"webhooks" => %{"nodes" => nodes}}}} when is_list(nodes) -> {:ok, Enum.filter(nodes, &symphony?(&1, own, ids))}
      {:ok, %{"errors" => [_ | _]}} -> {:error, "Linear didn't list its webhooks: Symphony's API key needs a workspace admin's access."}
      {:ok, _other} -> {:error, "Linear's list of webhooks couldn't be read."}
      {:error, _reason} -> {:error, "Linear couldn't be reached to move its webhook."}
    end
  end

  defp symphony?(%{"id" => id, "url" => url}, own, ids) when is_binary(url), do: id in ids or String.trim_trailing(url, "/") in own
  defp symphony?(_hook, _own, _ids), do: false

  defp move(%{"id" => id}, url, graphql) do
    case graphql.(@update, %{"id" => id, "url" => url}) do
      {:ok, %{"data" => %{"webhookUpdate" => %{"success" => true}}}} -> {:cont, :ok}
      {:ok, _refused} -> {:halt, {:error, "Linear refused to move its webhook: Symphony's API key needs a workspace admin's access."}}
      {:error, _reason} -> {:halt, {:error, "Linear couldn't be reached to move its webhook."}}
    end
  end
end
