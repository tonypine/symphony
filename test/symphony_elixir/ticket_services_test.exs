defmodule SymphonyElixir.TicketServicesTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{RepoManifest, TicketEvents, TicketServices}

  @repo_key "default"
  @issue_id "issue-ticket-services"

  setup do
    :ok = RunStore.clear()
    :ok = put_ticket_record(@issue_id, @repo_key)
    services = [%{"name" => "postgres", "version" => "16"}, %{"name" => "redis", "version" => "7"}]
    %{manifest: %RepoManifest{version: 6, products: [], raw: %{"services" => services}}}
  end

  defp record!(type, payload), do: {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, type, payload, [])

  test "the newest list attached counts, a name that is no service is left out, and the same list is recorded once", %{manifest: manifest} do
    assert TicketServices.attached(@issue_id) == []
    assert TicketServices.for_run(@issue_id, manifest) == []

    assert {:ok, %{attached: ["redis", "nats:2"], dropped: [dropped]}} =
             TicketServices.attach(@repo_key, @issue_id, ["redis", "sqlite", "nats:2", "redis"], junction: "grooming", run_id: "conductor-1")

    assert dropped =~ "sqlite is a file"
    assert TicketServices.attached(@issue_id) == ["redis", "nats:2"]
    assert [%{payload: %{services: ["redis", "nats:2"], junction: "grooming"}, run_id: "conductor-1"}] = TicketEvents.query(@issue_id, types: ["services.attached"])

    # A run starts with them as the manifest declares them, else as their name reads.
    redis = %{name: "redis", image: "redis:7", env: %{}, port: 6379}
    assert TicketServices.for_run(@issue_id, manifest) == [redis, %{name: "nats", image: "nats:2", env: %{}, port: 4222}]
    assert [%{image: "redis:7-alpine"}, _nats] = TicketServices.for_run(@issue_id, nil)

    assert {:ok, %{attached: ["redis", "nats:2"], dropped: []}} = TicketServices.attach(@repo_key, @issue_id, ["redis", "nats:2"])
    assert length(TicketEvents.query(@issue_id, types: ["services.attached"])) == 1

    # An empty list attaches none; at most 8 are kept.
    assert {:ok, %{attached: []}} = TicketServices.attach(@repo_key, @issue_id, [])
    assert TicketServices.attached(@issue_id) == []
    assert TicketServices.max() == 8
    assert {:ok, %{attached: attached}} = TicketServices.attach(@repo_key, @issue_id, Enum.map(1..10, &"acme/svc#{&1}"))
    assert length(attached) == 8

    # A name the ticket's record refuses (over 100 characters) attaches nothing.
    assert {:error, _reason} = TicketServices.attach(@repo_key, @issue_id, [String.duplicate("a", 80) <> "/" <> String.duplicate("b", 40)])
    assert length(TicketServices.attached(@issue_id)) == 8
  end

  test "the Conductor reads every service of the ticket, or one: declared, attached, running in the run that works now", %{manifest: manifest} do
    {:ok, _attached} = TicketServices.attach(@repo_key, @issue_id, ["redis", "nats"])
    # An earlier run ended; the one that works now started redis and, by its agent, mailpit.
    record!("run.dispatched", %{run_id: "run-1", host_id: "hst_1", kind: "implementation"})
    record!("service.started", %{run_id: "run-1", service: "postgres", image: "postgres:16", by: "agent"})
    record!("run.finished", %{run_id: "run-1", outcome: "passed"})
    record!("run.dispatched", %{run_id: "run-2", host_id: "hst_1", kind: "rework"})
    record!("service.started", %{run_id: "run-2", service: "redis", image: "redis:7", by: "conductor"})
    record!("service.started", %{run_id: "run-2", service: "mailpit", image: "axllent/mailpit:v1", by: "agent"})

    assert {:ok, [postgres, redis, nats, mailpit]} = TicketServices.read(@issue_id, manifest)

    assert postgres == %{
             "service" => "postgres",
             "image" => "postgres:16",
             "declared" => true,
             "attached" => false,
             "running" => false,
             "host" => "postgres",
             "port" => 5432,
             "env" => %{"DATABASE_URL" => "postgres://postgres@postgres:5432/postgres"}
           }

    assert %{"service" => "redis", "declared" => true, "attached" => true, "running" => true, "env" => %{"REDIS_URL" => "redis://redis:6379"}} = redis
    assert %{"service" => "nats", "image" => "nats:latest", "declared" => false, "attached" => true, "running" => false} = nats
    assert %{"service" => "mailpit", "image" => "axllent/mailpit:v1", "declared" => false, "attached" => false, "running" => true, "port" => nil} = mailpit

    assert {:ok, [^redis]} = TicketServices.read(@issue_id, manifest, "redis")
    assert {:ok, [%{"service" => "valkey", "declared" => false, "attached" => false, "running" => false}]} = TicketServices.read(@issue_id, manifest, "valkey")
    assert {:error, "sqlite is a file" <> _rest} = TicketServices.read(@issue_id, manifest, "sqlite")

    # Once the run ended nothing runs; a ticket with no run and no manifest reads only what is attached.
    record!("run.removed", %{run_id: "run-2", host_id: "hst_1"})
    assert {:ok, services} = TicketServices.read(@issue_id, manifest)
    assert Enum.map(services, &{&1["service"], &1["running"]}) == [{"postgres", false}, {"redis", false}, {"nats", false}]
    assert TicketServices.read("issue-with-no-event", nil) == {:ok, []}
  end
end
