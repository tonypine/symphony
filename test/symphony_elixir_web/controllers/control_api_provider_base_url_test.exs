defmodule SymphonyElixirWeb.ControlApiProviderBaseUrlTest do
  # `POST /control/providers/:provider/base_url` sets the endpoint claude reaches Anthropic at in
  # Symphony's own symphony.yml, for a Director that names no symphony.yml of its own. Rewrites the
  # app's config: not async.
  use SymphonyElixir.TestSupport

  import Plug.Conn
  import Plug.Test

  alias SymphonyElixir.{ProviderBaseUrls, Providers}
  alias SymphonyElixirWeb.ControlApiController

  setup do
    write_workflow_file!(Workflow.workflow_file_path(), max_concurrent_agents: 1)
    write_symphony_blocks!()
    :ok
  end

  describe "POST /control/providers/:provider/base_url" do
    @tag :tmp_dir
    test "sets the endpoint by editing the one line, keeping every other line and comment", %{tmp_dir: tmp_dir} do
      file = Path.join(tmp_dir, "symphony.yml")

      text = """
      # Symphony's settings, edited by hand.
      execution:
        providers:
          anthropic:
            reserve: 0.9 # where new runs stop
      """

      File.write!(file, text)

      conn = post_base_url("anthropic", %{"base_url" => " https://llm-gateway.example.com/ "}, file: file)
      assert conn.status == 200
      assert body(conn) == %{"action" => "set_base_url", "provider" => "anthropic", "base_url" => "https://llm-gateway.example.com"}

      assert {:ok, %{"execution" => %{"providers" => %{"anthropic" => %{"reserve" => 0.9, "base_url" => "https://llm-gateway.example.com"}}}}} =
               YamlElixir.read_from_file(file)

      assert File.read!(file) =~ "reserve: 0.9 # where new runs stop"

      for none <- [nil, ""] do
        conn = post_base_url("anthropic", %{"base_url" => none}, file: file)
        assert body(conn) == %{"action" => "set_base_url", "provider" => "anthropic", "base_url" => nil}
        assert {:ok, %{"execution" => %{"providers" => %{"anthropic" => %{"base_url" => nil}}}}} = YamlElixir.read_from_file(file)
      end
    end

    @tag :tmp_dir
    test "another provider, or a value that is not an http(s) address, is a 422 and leaves the file", %{tmp_dir: tmp_dir} do
      file = Path.join(tmp_dir, "symphony.yml")
      File.write!(file, "execution:\n  providers:\n    anthropic:\n      reserve: 0.9\n")
      before = File.read!(file)

      for url <- ["ftp://example.com", "not a url", 8080] do
        conn = post_base_url("anthropic", %{"base_url" => url}, file: file)
        assert conn.status == 422, "#{inspect(url)} answered #{conn.status}"
        assert body(conn)["error"]["message"] =~ "is not an endpoint"
      end

      missing = post_base_url("anthropic", %{}, file: file)
      assert missing.status == 422
      assert body(missing)["error"]["message"] =~ "needs base_url"

      other = post_base_url("openrouter", %{"base_url" => "https://example.com"}, file: file)
      assert other.status == 422
      assert body(other)["error"]["message"] == "OpenRouter's endpoint is Symphony's own; only Anthropic's can be set."

      assert File.read!(file) == before
    end

    @tag :tmp_dir
    test "a file the line editor can't change is a 502 with why", %{tmp_dir: tmp_dir} do
      inline = Path.join(tmp_dir, "symphony.yml")
      File.write!(inline, "execution: {providers: {anthropic: {reserve: 0.9}}}\n")

      conn = post_base_url("anthropic", %{"base_url" => "https://example.com"}, file: inline)
      assert conn.status == 502

      assert %{"code" => "config_error", "message" => "Symphony couldn't change execution.providers.anthropic.base_url in symphony.yml (execution: is not an indented block); edit it by hand."} =
               body(conn)["error"]

      missing = post_base_url("anthropic", %{"base_url" => "https://example.com"}, file: Path.join(tmp_dir, "missing.yml"))
      assert missing.status == 502
      assert body(missing)["error"]["message"] =~ ":enoent"
    end

    test "Symphony's own file gets the endpoint, and the settings read show it" do
      assert {:ok, %{base_url: "http://127.0.0.1:8099"}} = ProviderBaseUrls.set("anthropic", "http://127.0.0.1:8099", [])
      assert Providers.base_urls(Config.settings!()) == %{"anthropic" => "http://127.0.0.1:8099"}
    end
  end

  defp post_base_url(provider, params, provider_base_urls) do
    params = Map.put(params, "provider", provider)

    conn(:post, "/api/v1/control/providers/#{provider}/base_url", Jason.encode!(params))
    |> put_req_header("content-type", "application/json")
    |> assign(:provider_base_urls, provider_base_urls)
    |> Map.put(:params, params)
    |> Map.put(:body_params, params)
    |> ControlApiController.provider_base_url(params)
  end

  defp body(conn), do: Jason.decode!(conn.resp_body)
end
