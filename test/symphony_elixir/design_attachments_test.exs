defmodule SymphonyElixir.DesignAttachmentsTest do
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog

  alias SymphonyElixir.{Artifacts, DesignAttachments, TicketEvents, TicketState}
  alias SymphonyElixir.Conductor.Grooming

  @upload "https://uploads.linear.app/org/asset"
  @repo_key "default"

  setup do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "linear", tracker_api_token: "lin_api_test")
    :ok = RunStore.clear()
    %{settings: Config.settings!()}
  end

  test "keeps the ticket's HTML screens and images on its record, newest per title, and never twice", %{settings: settings} do
    nodes = [
      %{"title" => "Before and after.png", "url" => "#{@upload}/shot", "createdAt" => "2026-10-02T00:00:00Z"},
      %{"title" => "PR #12", "url" => "https://github.com/acme/app/pull/12", "createdAt" => "2026-10-02T00:00:00Z"},
      %{"title" => "screens.html", "url" => "#{@upload}/old", "createdAt" => "2026-10-01T00:00:00Z"},
      %{"title" => "screens.html", "url" => "#{@upload}/new", "createdAt" => "2026-10-03T00:00:00Z"},
      %{"title" => "Flow diagram", "url" => "#{@upload}/flow.svg", "createdAt" => "2026-10-01T00:00:00Z"},
      %{"title" => "notes.txt", "url" => "#{@upload}/notes", "createdAt" => "2026-10-01T00:00:00Z"},
      %{"title" => "mock.png", "url" => "https://evil.example/mock.png", "createdAt" => "2026-10-01T00:00:00Z"},
      %{"title" => nil, "url" => "#{@upload}/untitled.png"}
    ]

    recipient = self()

    linear_client = fn query, variables, _opts ->
      send(recipient, {:linear_query, query, variables})
      {:ok, %{"data" => %{"issue" => %{"identifier" => "TP-900", "attachments" => %{"nodes" => nodes}}}}}
    end

    download_client = fn url, opts ->
      send(recipient, {:download, url, opts[:headers]})
      {:ok, %{status: 200, body: "body of #{url}"}}
    end

    opts = [settings: settings, linear_client: linear_client, download_client: download_client]

    assert [
             %{title: "screens.html", extension: ".html", artifact: screens, identifier: "TP-900"},
             %{title: "Before and after.png", extension: ".png", artifact: shot},
             %{title: "Flow diagram", extension: ".svg"}
           ] = DesignAttachments.store(@repo_key, %{id: "issue-qa", identifier: "TP-900"}, opts)

    assert_received {:linear_query, "query SymphonyDesignAttachments" <> _rest, %{id: "issue-qa", first: 50}}
    assert_received {:download, "https://uploads.linear.app/org/asset/new", [{"authorization", "lin_api_test"}]}
    refute_received {:download, "https://uploads.linear.app/org/asset/old", _headers}
    refute_received {:download, "https://evil.example/mock.png", _headers}

    assert {:ok, path} = Artifacts.path(screens)
    assert File.read!(path) == "body of #{@upload}/new"
    assert {:ok, %{label: "Before and after.png", kind: "file", issue_id: "issue-qa"}} = Artifacts.get(shot)

    assert [%{type: "design.stored", artifacts: artifacts, payload: %{identifier: "TP-900"}}] = TicketEvents.query("issue-qa", types: ["design.stored"])
    assert screens in artifacts

    assert [%{title: "screens.html", artifact: ^screens, identifier: "TP-900"}, %{title: "Before and after.png", artifact: ^shot} | _rest] =
             DesignAttachments.list("issue-qa")

    no_call = fn _query, _variables, _opts -> flunk("Linear must not be read twice") end
    assert [] = DesignAttachments.store(@repo_key, %{id: "issue-qa"}, Keyword.put(opts, :linear_client, no_call))
    assert length(TicketEvents.query("issue-qa", types: ["design.stored"])) == 1
  end

  test "reads a ticket's attachments by its linear reference, and none without one", %{settings: settings} do
    recipient = self()

    linear_client = fn _query, variables, _opts ->
      send(recipient, {:linear_query, variables})
      {:ok, %{"data" => %{"issue" => %{"identifier" => "LIN-7", "attachments" => %{"nodes" => []}}}}}
    end

    opts = [settings: settings, linear_client: linear_client]
    :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "sym-104", %{issue_identifier: "QA-104", references: [%{system: "linear", id: "lin-uuid-7"}]}))
    :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "sym-local", %{issue_identifier: "QA-300", references: []}))

    assert [] = DesignAttachments.store(@repo_key, %{id: "sym-104", identifier: "QA-104"}, opts)
    assert_received {:linear_query, %{id: "lin-uuid-7", first: 50}}

    assert [] = DesignAttachments.store(@repo_key, %{id: "sym-local", identifier: "QA-300"}, opts)
    refute_received {:linear_query, _variables}
  end

  test "skips files it cannot download, and a failed read stores nothing", %{settings: settings} do
    nodes = for title <- ["a.png", "b.png", "c.png", "d.png"], do: %{"title" => title, "url" => "#{@upload}/#{title}"}
    linear_client = fn _query, _variables, _opts -> {:ok, %{"data" => %{"issue" => %{"identifier" => "TP-900", "attachments" => %{"nodes" => nodes}}}}} end

    download_client = fn url, _opts ->
      cond do
        String.ends_with?(url, "a.png") -> {:ok, %{status: 200, body: "ok"}}
        String.ends_with?(url, "b.png") -> {:ok, %{status: 403, body: "denied"}}
        String.ends_with?(url, "c.png") -> {:error, :timeout}
        String.ends_with?(url, "d.png") -> {:ok, %{status: 200, body: :binary.copy("x", 20 * 1024 * 1024 + 1)}}
      end
    end

    log =
      capture_log(fn ->
        assert [%{title: "a.png"}] =
                 DesignAttachments.store(@repo_key, %{id: "issue-qa"}, settings: settings, linear_client: linear_client, download_client: download_client)
      end)

    assert log =~ ~s(Could not keep the design file "b.png" of TP-900: {:http_status, 403})
    assert log =~ ":timeout"
    assert log =~ "{:too_large, 20971521}"

    for answer <- [{:error, :linear_down}, {:ok, %{"data" => %{"issue" => nil}}}] do
      log = capture_log(fn -> assert [] = DesignAttachments.store(@repo_key, %{id: "issue-other"}, settings: settings, linear_client: fn _q, _v, _o -> answer end) end)
      assert log =~ "Could not read the design attachments of issue_id=issue-other"
    end

    assert DesignAttachments.list("issue-other") == []
  end

  test "names the ticket by its record when Linear gives no identifier, sends no key when none is set, and records nothing without a design file", %{settings: settings} do
    nodes = [%{"title" => "???", "url" => "#{@upload}/x.webp"}]
    linear_client = fn _query, _variables, _opts -> {:ok, %{"data" => %{"issue" => %{"attachments" => %{"nodes" => nodes}}}}} end
    recipient = self()

    download_client = fn _url, opts ->
      send(recipient, {:headers, opts[:headers]})
      {:ok, %{status: 200, body: "img"}}
    end

    settings = put_in(settings.tracker.api_key, nil)

    assert [%{title: "???", extension: ".webp", identifier: "TP-900"}] =
             DesignAttachments.store(@repo_key, %{id: "issue-qa", identifier: "TP-900"}, settings: settings, linear_client: linear_client, download_client: download_client)

    assert_received {:headers, []}

    nothing = fn _query, _variables, _opts -> {:ok, %{"data" => %{"issue" => %{"identifier" => "TP-901", "attachments" => %{"nodes" => []}}}}} end
    assert [] = DesignAttachments.store(@repo_key, %{id: "issue-plain"}, settings: settings, linear_client: nothing)
    assert TicketEvents.query("issue-plain", types: ["design.stored"]) == []
  end

  test "logs a record it cannot write and still returns the files it kept", %{settings: settings} do
    title = String.duplicate("t", 300) <> ".png"
    nodes = [%{"title" => title, "url" => "#{@upload}/long"}]
    linear_client = fn _query, _variables, _opts -> {:ok, %{"data" => %{"issue" => %{"identifier" => "TP-902", "attachments" => %{"nodes" => nodes}}}}} end
    download_client = fn _url, _opts -> {:ok, %{status: 200, body: "img"}} end

    log =
      capture_log(fn ->
        assert [%{title: ^title}] =
                 DesignAttachments.store(@repo_key, %{id: "issue-long"}, settings: settings, linear_client: linear_client, download_client: download_client)
      end)

    assert log =~ "Could not record the design files of issue_id=issue-long"
    assert DesignAttachments.list("issue-long") == []
  end

  test "reads nothing on other trackers, without an issue id or without the repository's settings", %{settings: settings} do
    no_call = fn _query, _variables, _opts -> flunk("Linear must not be called") end

    assert [] = DesignAttachments.store(@repo_key, %{id: "issue-qa"}, settings: put_in(settings.tracker.kind, "memory"), linear_client: no_call)
    assert [] = DesignAttachments.store(@repo_key, %{id: nil}, linear_client: no_call)
    assert [] = DesignAttachments.store("no-such-repo", %{id: "issue-qa"}, linear_client: no_call)
    assert DesignAttachments.list(nil) == []
  end

  test "filing a ticket with design attachments keeps them on its record with its ask", %{settings: settings} do
    nodes = [%{"title" => "screens.html", "url" => "#{@upload}/screens"}]

    linear_client = fn _query, _variables, _opts ->
      {:ok, %{"data" => %{"issue" => %{"identifier" => "TP-910", "attachments" => %{"nodes" => nodes}}}}}
    end

    download_client = fn _url, _opts -> {:ok, %{status: 200, body: "<html>screens</html>"}} end
    issue = %Issue{id: "issue-filed", identifier: "TP-910", title: "Show the screens", description: "Draw the page as the screens show."}

    opts = [settings: settings, linear_client: linear_client, download_client: download_client]
    assert :ok = Grooming.record_ask(@repo_key, issue, %{}, [], opts)

    assert [%{title: "screens.html", identifier: "TP-910", artifact: artifact}] = DesignAttachments.list("issue-filed")
    assert {:ok, path} = Artifacts.path(artifact)
    assert File.read!(path) == "<html>screens</html>"
  end
end
