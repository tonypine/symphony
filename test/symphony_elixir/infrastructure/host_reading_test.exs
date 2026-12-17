defmodule SymphonyElixir.Infrastructure.HostReadingTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.DeployWorld
  alias SymphonyElixir.Infrastructure.{CommandStream, HostReading}

  defp asking(fun) do
    host = %{id: "hst_reading#{System.unique_integer([:positive])}"}
    DeployWorld.listen(host)
    asked = Task.async(fn -> fun.(host.id) end)
    assert_receive {CommandStream, :command, command}
    {host.id, asked, command}
  end

  test "the host asked answers, once; another host can't" do
    {host_id, asked, command} = asking(&HostReading.projects(&1, ["app"]))
    assert %{type: "host.read_projects", projects: ["app"], request_id: id} = command
    assert HostReading.answer("hst_other", id, %{"projects" => []}) == {:error, :not_found}
    assert HostReading.answer(host_id, id, %{"projects" => [%{"name" => "app"}]}) == :ok
    assert Task.await(asked) == {:ok, [%{"name" => "app"}]}
    assert HostReading.answer(host_id, id, %{"projects" => []}) == {:error, :not_found}
  end

  test "how much the data holds is asked apart, and what can't be read is left out" do
    {host_id, asked, command} = asking(&HostReading.data_sizes(&1, "data"))
    assert %{type: "host.read_projects", projects: ["data"], sizes: true} = command
    containers = [%{"service" => "postgres", "data_bytes" => 9}, %{"service" => "redis"}]
    :ok = HostReading.answer(host_id, command.request_id, %{"projects" => [%{"name" => "data", "containers" => containers}]})
    assert Task.await(asked) == {:ok, %{"postgres" => 9}}

    {host_id, asked, command} = asking(&HostReading.data_sizes(&1, "data"))
    :ok = HostReading.answer(host_id, command.request_id, %{"error" => "no docker"})
    assert Task.await(asked) == {:error, "The host could not read it: no docker."}
    assert HostReading.data_sizes("hst_away", "data") == {:error, "The host is not connected."}
  end

  test "a password goes to who asked, and is hidden from the reader's own reports" do
    {host_id, asked, command} = asking(&HostReading.passwords(&1, "data", %{"postgres" => "postgres_password"}))
    assert %{type: "host.read_passwords", project: "data", secrets: %{"postgres" => "postgres_password"}} = command
    assert HostReading.answer(host_id, command.request_id, %{"passwords" => %{"postgres" => "marker"}}) == :ok
    assert Task.await(asked) == {:ok, %{"postgres" => "marker"}}
    hidden = HostReading.format_status(%{message: "marker", state: %{}, log: []})
    assert hidden == %{message: :hidden, state: :hidden, log: []}
  end

  test "what the host could not read, an answer that does not read and a host that is away each say so" do
    {host_id, asked, command} = asking(&HostReading.passwords(&1, "data", %{}))
    :ok = HostReading.answer(host_id, command.request_id, %{"error" => "no file"})
    assert Task.await(asked) == {:error, "The host could not read it: no file."}

    {host_id, asked, command} = asking(&HostReading.projects(&1, []))
    :ok = HostReading.answer(host_id, command.request_id, %{"projects" => "x"})
    assert Task.await(asked) == {:error, "The host's answer could not be read."}
    assert HostReading.projects("hst_away", ["app"]) == {:error, "The host is not connected."}
  end

  test "a host that does not answer is asked no more" do
    {host_id, asked, %{request_id: id}} = asking(&HostReading.projects(&1, ["app"]))
    send(HostReading, {:unanswered, id})
    assert Task.await(asked) == {:error, "The host did not answer."}
    assert HostReading.answer(host_id, id, %{}) == {:error, :not_found}
    assert DeployWorld.listen(%{id: host_id}) == []
    send(HostReading, {:unanswered, id})
    assert HostReading.answer(host_id, id, %{}) == {:error, :not_found}
  end
end
