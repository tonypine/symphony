defmodule SymphonyElixir.Runner.PortHolderTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Runner.PortHolder

  # The host agent's two answers, which its own Go test serves too.
  @fixtures Path.expand("../../support/fixtures/host_agent/port_holder", __DIR__)

  setup do
    root = Path.join(System.tmp_dir!(), "ph-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root, socket: Path.join(root, "agent.sock")}
  end

  describe "on Linux, the /proc tree" do
    test "names the process listening on the port, with its process group, user and command", %{root: root} do
      proc_tree(root)

      assert PortHolder.lookup(8090, os: {:unix, :linux}, proc_root: root) ==
               {:ok, %{pid: 4242, pgid: 4240, user: "1001", command: "beam.smp -- serve (x) y"}}

      # Listening over IPv6 only, on 4443: found in tcp6.
      assert {:ok, %{pid: 4243, pgid: 4243, user: ""}} = PortHolder.proc(4443, root)
    end

    test "answers none when nothing listens on the port, or when no process holds its socket", %{root: root} do
      proc_tree(root)
      # 9000 is only connected to (not LISTEN); 7000 listens, but no process holds its inode.
      assert PortHolder.proc(9000, root) == :none
      assert PortHolder.proc(7000, root) == :none
      empty = Path.join(root, "empty")
      File.mkdir_p!(empty)
      assert PortHolder.proc(8090, empty) == :none
    end
  end

  describe "on macOS, the host agent" do
    test "both of its answers decode" do
      assert PortHolder.decode(File.read!(Path.join(@fixtures, "holder.json"))) ==
               {:ok, %{pid: 60_263, pgid: 60_263, user: "symphony-run-symphony-SY-46", command: "beam.smp"}}

      assert PortHolder.decode(File.read!(Path.join(@fixtures, "none.json"))) == :none
      assert {:error, {:port_holder_unreadable, "{}"}} = PortHolder.decode("{}")
    end

    test "is asked on its socket, and its refusal or absence is an error", %{socket: socket} do
      serve(socket, "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(holder_json())}\r\n\r\n" <> holder_json())
      assert {:ok, %{pid: 60_263, pgid: 60_263}} = PortHolder.lookup(8090, os: {:unix, :darwin}, agent_socket: socket)
      assert_receive {:request, "GET /run/port-holder?port=8090 HTTP/1.1"}

      serve(socket, "HTTP/1.1 404 Not Found\r\nContent-Length: 10\r\n\r\nnot here\r\n")
      assert PortHolder.agent(8090, socket) == {:error, {:port_holder_refused, 404, "not here"}}

      File.rm(socket)
      assert {:error, _unreachable} = PortHolder.agent(8090, socket)
      assert PortHolder.lookup(8090, os: {:unix, :darwin}) == {:error, :no_agent_socket}
    end
  end

  defp holder_json, do: File.read!(Path.join(@fixtures, "holder.json"))

  # A /proc tree: pid 4242 listens on 127.0.0.1:8090 (inode 111), pid 4243 on [::]:4443 (inode
  # 222), pid 4244 holds a connection on 9000 (inode 333), 7000 listens with no holder (inode 444),
  # and pid 4245 has no fd folder it can read.
  defp proc_tree(root) do
    net = Path.join(root, "net")
    File.mkdir_p!(net)
    header = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"

    File.write!(Path.join(net, "tcp"), [
      header,
      "   0: 0100007F:1F9A 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1001        0 111 1 0000000000000000 100 0 0 10 0\n",
      "   1: 0100007F:2328 0100007F:C350 01 00000000:00000000 00:00000000 00000000  1001        0 333 1 0000000000000000 100 0 0 10 0\n",
      "   2: 0100007F:1B58 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1001        0 444 1 0000000000000000 100 0 0 10 0\n"
    ])

    File.write!(Path.join(net, "tcp6"), [
      header,
      "   0: 00000000000000000000000000000000:115B 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  1001        0 222 1 0000000000000000 100 0 0 10 0\n"
    ])

    process(root, "4242", ["socket:[999]", "socket:[111]"], "4242 (beam.smp (x)) S 1 4240 4240 0", "beam.smp\0--\0serve\0(x) y\0")
    process(root, "4243", ["socket:[222]"], "4243 (sh) S 1 4243 4243 0", "sh\0")
    # A file of its fd folder that is no link, and a process whose status cannot be read.
    File.write!(Path.join([root, "4242", "fd", "9"]), "")
    File.rm!(Path.join([root, "4243", "status"]))
    process(root, "4244", ["socket:[333]"], "4244 (curl) S 1 4244 4244 0", "curl\0")
    File.mkdir_p!(Path.join(root, "4245"))
    File.mkdir_p!(Path.join(root, "self"))
  end

  defp process(root, pid, links, stat, cmdline) do
    fd = Path.join([root, pid, "fd"])
    File.mkdir_p!(fd)
    for {link, n} <- Enum.with_index(links), do: File.ln_s!(link, Path.join(fd, "#{n}"))
    File.write!(Path.join([root, pid, "stat"]), stat)
    File.write!(Path.join([root, pid, "cmdline"]), cmdline)
    File.write!(Path.join([root, pid, "status"]), "Name:\tx\nUid:\t1001\t1001\t1001\t1001\n")
  end

  # A host agent on `socket` that answers one request with `answer`, telling the test its line.
  defp serve(socket, answer) do
    File.rm(socket)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, socket}, active: false])
    test = self()

    acceptor =
      spawn_link(fn ->
        {:ok, connection} = :gen_tcp.accept(listener)
        {:ok, request} = :gen_tcp.recv(connection, 0)
        send(test, {:request, request |> String.split("\r\n") |> hd()})
        :ok = :gen_tcp.send(connection, answer)
        :gen_tcp.close(connection)
        :gen_tcp.close(listener)
      end)

    :ok = :gen_tcp.controlling_process(listener, acceptor)
  end
end
