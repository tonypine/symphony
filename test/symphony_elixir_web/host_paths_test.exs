defmodule SymphonyElixirWeb.HostPathsTest do
  use ExUnit.Case, async: true

  import Plug.Test

  alias SymphonyElixirWeb.HostPaths

  test "the paths hosts use reach Symphony's endpoint; the rest is not found" do
    assert HostPaths.init([]) == SymphonyElixirWeb.Endpoint

    conn = HostPaths.call(conn(:get, "/"), SymphonyElixirWeb.Endpoint)
    assert conn.status == 404
    assert Jason.decode!(conn.resp_body)["error"]["code"] == "not_found"

    conn = HostPaths.call(conn(:get, "/api/v1/state"), SymphonyElixirWeb.Endpoint)
    assert conn.status == 404
  end
end
