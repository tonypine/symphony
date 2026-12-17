defmodule SymphonyElixirWeb.DataCopyTest do
  # A copy of a site's data between two hosts (SymphonyElixir.Infrastructure.DataCopy), through the agent channel as the
  # two Go agents use it.
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, post: 3, json_response: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{CommandStream, DataCopy}
  alias SymphonyElixir.Infrastructure.HostCommand.Carriers
  alias SymphonyElixir.RemoteRuns.Control

  @endpoint SymphonyElixirWeb.Endpoint

  setup context do
    :ok = RunStore.clear()
    Application.put_env(:symphony_elixir, :data_copy_timings, Map.get(context, :timings, []))
    Application.put_env(:symphony_elixir, :host_command_wait_ms, 60)

    on_exit(fn ->
      RunStore.clear()
      Application.delete_env(:symphony_elixir, :data_copy_timings)
      Application.delete_env(:symphony_elixir, :host_command_wait_ms)
    end)

    config = :symphony_elixir |> Application.get_env(@endpoint, []) |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64))
    Application.put_env(:symphony_elixir, @endpoint, config)
    start_supervised!({@endpoint, []})
    [from, to, other] = for name <- ["old", "new", "other"], do: host!(name)
    id = "cpy_#{System.unique_integer([:positive])}"
    :ok = DataCopy.start(%{id: id, from: %{host_id: from.id, project: "by-hand"}, to: %{host_id: to.id, project: "shop-production"}, services: ["postgres", "redis"]})
    %{from: from, to: to, other: other, copy: id}
  end

  defp host!(name) do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, enrolled} = Infrastructure.enrol_host(token, %{name: name, agent_version: "0.1.0"})
    %{host: %{id: id}, agent_credential: credential} = enrolled
    %{id: id, credential: credential}
  end

  defp ask(host, method, path, body \\ %{}) do
    conn = build_conn() |> put_req_header("authorization", "Bearer " <> host.credential) |> put_req_header("content-type", "application/json")
    path = "/agent/data_copies/" <> path
    if method == :get, do: get(conn, path), else: post(conn, path, Jason.encode!(body))
  end

  defp piece(number, data, more \\ %{}), do: Map.merge(%{number: number, service: "postgres", data: Base.encode64(data)}, more)
  defp put(host, id, piece), do: ask(host, :post, "#{id}/pieces", piece)
  defp copied(rows), do: %{"postgres" => %{"sha256" => "s", "bytes" => 3, "counts" => %{"public.notes" => rows}}}

  defp until(check, tries \\ 300) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("it never came")
      true -> Process.sleep(10) && until(check, tries - 1)
    end
  end

  test "each host is told its side, the pieces go from one to the other in order, and what both say is the copy's end", %{from: from, to: to, copy: id} do
    {:ok, sent} = CommandStream.connect(from.id, nil)
    assert [%{type: "data.copy", side: "sends", project: "by-hand", copy_id: ^id, services: ["postgres", "redis"]}] = sent
    {:ok, sent} = CommandStream.connect(to.id, nil)
    assert [%{side: "receives", project: "shop-production"}] = sent

    # Nothing came yet.
    assert to |> ask(:get, "#{id}/pieces/1") |> json_response(200) == %{"piece" => nil}
    assert from |> put(id, piece(1, "abc")) |> json_response(200) == %{"ok" => true}
    # Sent again after an answer that was lost.
    assert from |> put(id, piece(1, "abc")) |> json_response(200) == %{"ok" => true}
    assert from |> put(id, piece(3, "x")) |> json_response(422) |> get_in(["error", "code"]) == "gap"
    assert from |> put(id, piece(2, "", %{end: true, sha256: "sum"})) |> json_response(200)
    assert DataCopy.standing(id) == {:going, 3}

    first = %{"number" => 1, "service" => "postgres", "data" => Base.encode64("abc"), "end" => false, "sha256" => ""}
    assert to |> ask(:get, "#{id}/pieces/1") |> json_response(200) == %{"piece" => first}
    assert to |> ask(:get, "#{id}/pieces/1") |> json_response(200) == %{"piece" => first}
    assert %{"piece" => %{"end" => true, "sha256" => "sum", "data" => ""}} = to |> ask(:get, "#{id}/pieces/2") |> json_response(200)
    # What was taken is kept no more.
    assert to |> ask(:get, "#{id}/pieces/1") |> json_response(422)
    assert to |> ask(:post, "#{id}/alive") |> json_response(200)

    assert from |> ask(:post, "#{id}/end", %{services: copied(3)}) |> json_response(200)
    assert {:going, 3} = DataCopy.standing(id)
    assert to |> ask(:post, "#{id}/end", %{services: copied(2)}) |> json_response(200)
    assert DataCopy.standing(id) == {:done, %{sent: copied(3), received: copied(2)}}
    # It is over: a host that comes back is not told to begin.
    assert CommandStream.connect(to.id, nil) == {:ok, []}
  end

  test "a host reaches the copies it has a part in, and only its part", %{from: from, to: to, other: other, copy: id} do
    not_theirs = [
      {other, :post, "#{id}/alive", %{}},
      {to, :post, "#{id}/pieces", piece(1, "a")},
      {from, :get, "#{id}/pieces/1", %{}},
      {from, :post, "cpy_none/alive", %{}}
    ]

    for {host, method, path, body} <- not_theirs do
      assert %{"error" => %{"code" => "not_found", "message" => "Symphony carries no such copy" <> _}} = host |> ask(method, path, body) |> json_response(404)
    end

    bad = [%{}, %{number: 1, service: "postgres", data: "not base64"}, %{number: "x", service: "postgres", data: ""}]
    for body <- bad, do: assert(from |> put(id, body) |> json_response(422))
    assert from |> ask(:post, "#{id}/end") |> json_response(422)
  end

  test "a side that fails ends the other with its words, and the first failure is the copy's", %{from: from, to: to, copy: id} do
    assert to |> ask(:post, "#{id}/end", %{error: "postgres: no space left"}) |> json_response(200)
    assert DataCopy.standing(id) == {:failed, "postgres: no space left"}
    assert %{"error" => %{"code" => "copy_failed", "message" => "postgres: no space left"}} = from |> put(id, piece(1, "a")) |> json_response(409)
    assert from |> ask(:post, "#{id}/end", %{error: "given up"}) |> json_response(409)
    :ok = DataCopy.give_up(id, "later")
    assert DataCopy.standing(id) == {:failed, "postgres: no space left"}
  end

  test "an agent that declines its side ends the copy", %{from: from, copy: id} do
    {:ok, [%{id: command_id}]} = CommandStream.connect(from.id, nil)
    _declined = Control.decline(from.id, command_id, "environments are off on this host", :for_now)
    assert DataCopy.standing(id) == {:failed, "environments are off on this host"}
  end

  test "what the new host did not take yet holds the old one, and none of it is in a crash's report", %{from: from, copy: id} do
    half = String.duplicate("a", 512 * 1024)
    for number <- 1..8, do: assert(from |> put(id, piece(number, half)) |> json_response(200))
    assert %{"error" => %{"code" => "full"}} = from |> put(id, piece(9, "the-site's-row")) |> json_response(503)

    status = %{state: %{request: 1, failure: nil, pieces: ["the-site's-row"]}, message: "the-site's-row", log: ["the-site's-row"], reason: :x}
    refute inspect(DataCopy.format_status(status)) =~ "row"
    assert DataCopy.format_status(status).reason == :x
  end

  @tag timings: [check_ms: 10, silent_ms: 80, keep_ended_ms: 100]
  test "a host that is not heard ends the copy, whose process goes a while after", %{to: to, copy: id} do
    until(fn ->
      ask(to, :post, "#{id}/alive")
      match?({:failed, _why}, DataCopy.standing(id))
    end)

    assert DataCopy.standing(id) == {:failed, "The host the site is on was not heard for a minute"}
    until(fn -> DataCopy.standing(id) == :not_found end)
  end

  @tag timings: [check_ms: 10, silent_ms: 80]
  test "the new host, silent, is named as that", %{from: from, copy: id} do
    until(fn ->
      ask(from, :post, "#{id}/alive")
      match?({:failed, _why}, DataCopy.standing(id))
    end)

    assert DataCopy.standing(id) == {:failed, "The host the site moves to was not heard for a minute"}
  end

  test "a copy whose process does not answer goes on, one that is gone is none", %{from: from, copy: id} do
    [{pid, _value}] = Registry.lookup(Carriers.Registry, id)
    :sys.suspend(pid)
    assert DataCopy.standing(id) == {:going, 0}
    :sys.resume(pid)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    assert DataCopy.standing(id) == :not_found
    assert from |> ask(:post, "#{id}/alive") |> json_response(404)
  end
end
