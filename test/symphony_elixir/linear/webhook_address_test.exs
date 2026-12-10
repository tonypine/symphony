defmodule SymphonyElixir.Linear.WebhookAddressTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Linear.WebhookAddress

  @new "https://symphony.tp.dev.br"

  # Linear's API: lists `hooks`, and answers each update with `update`; tells the test each request.
  defp linear(hooks, update \\ {:ok, %{"data" => %{"webhookUpdate" => %{"success" => true}}}}) do
    test = self()

    fn query, variables ->
      send(test, {:linear, query, variables})
      if String.starts_with?(query, "query"), do: hooks, else: update
    end
  end

  defp listed(urls), do: {:ok, %{"data" => %{"webhooks" => %{"nodes" => Enum.with_index(urls, &%{"id" => "wh#{&2}", "url" => &1})}}}}

  @own ["https://mac.tail.ts.net:8443"]

  test "Symphony's webhooks move: those at its own addresses and those it moved before; every other stays" do
    hooks =
      listed([
        "https://mac.tail.ts.net:8443/api/v1/linear/webhook",
        "https://other-symphony.example.com/api/v1/linear/webhook",
        "https://other.example.com/hooks",
        @new <> "/api/v1/linear/webhook",
        "https://moved-before.example.com/api/v1/linear/webhook",
        nil
      ])

    moved = WebhookAddress.move_to(@new <> "/", own: @own, ids: ["wh4"], graphql: linear(hooks), enabled: true)
    assert moved == {:ok, ["wh0", "wh3", "wh4"]}
    assert_received {:linear, "query" <> _, %{}}
    assert_received {:linear, "mutation" <> _, %{"id" => "wh0", "url" => "https://symphony.tp.dev.br/api/v1/linear/webhook"}}
    assert_received {:linear, "mutation" <> _, %{"id" => "wh4", "url" => "https://symphony.tp.dev.br/api/v1/linear/webhook"}}
    refute_received {:linear, "mutation" <> _, _variables}
    assert WebhookAddress.path() == "/api/v1/linear/webhook"
  end

  test "nothing to move: Linear's webhooks are off, Symphony has none, or the one it has is already there" do
    assert WebhookAddress.move_to(@new, graphql: linear(listed([])), enabled: false) == :none
    refute_received {:linear, _query, _variables}
    assert WebhookAddress.move_to(@new, graphql: linear(listed(["https://x.example.com/api/v1/linear/webhook"])), enabled: true) == :none
    assert WebhookAddress.move_to(@new, graphql: linear(listed([@new <> "/api/v1/linear/webhook"])), enabled: true) == {:ok, ["wh0"]}
    refute_received {:linear, "mutation" <> _, _variables}
  end

  test "Linear refusing or out of reach is a sentence" do
    admin = "Linear didn't list its webhooks: Symphony's API key needs a workspace admin's access."
    forbidden = linear({:ok, %{"errors" => [%{"message" => "forbidden"}]}})
    assert WebhookAddress.move_to(@new, graphql: forbidden, enabled: true) == {:error, admin}
    assert WebhookAddress.move_to(@new, graphql: linear({:ok, %{}}), enabled: true) == {:error, "Linear's list of webhooks couldn't be read."}
    assert WebhookAddress.move_to(@new, graphql: linear({:error, :timeout}), enabled: true) == {:error, "Linear couldn't be reached to move its webhook."}

    hooks = listed(["https://old.example.com/api/v1/linear/webhook"])
    refused = {:ok, %{"errors" => [%{"message" => "forbidden"}]}}

    assert WebhookAddress.move_to(@new, own: ["https://old.example.com"], graphql: linear(hooks, refused), enabled: true) ==
             {:error, "Linear refused to move its webhook: Symphony's API key needs a workspace admin's access."}

    assert WebhookAddress.move_to(@new, ids: ["wh0"], graphql: linear(hooks, {:error, :closed}), enabled: true) ==
             {:error, "Linear couldn't be reached to move its webhook."}
  end

  test "by default it asks whether Linear's webhooks are on" do
    # The test configuration has them off.
    assert WebhookAddress.move_to(@new, graphql: linear(listed([]))) == :none
    assert WebhookAddress.move_to(@new) == :none
  end
end
