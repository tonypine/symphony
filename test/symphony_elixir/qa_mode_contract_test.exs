defmodule SymphonyElixir.QaModeContractTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.{QaModeContract, RepoManifest, WorkflowPreview}

  @heading "QA mode, what the runner gives the app:"
  @macos_app %{"build" => "make app", "app" => "build/App.app"}
  @pr %{url: "https://github.com/o/r/pull/1", number: 1, title: "QA", base_ref: "main", head_ref: "qa", intent: "fix", body: ""}

  defp preview!(auto_review) do
    path = Workflow.workflow_file_path()
    write_workflow_file!(path, prompt: "You are working on `{{ issue.identifier }}`", auto_review: auto_review)
    assert {:ok, prompt} = WorkflowPreview.render(file: path, agent_kind: "claude", repo_key: "default")
    prompt
  end

  defp settings!(playbooks) do
    config = %{
      "tracker" => %{"kind" => "memory"},
      "auto_review" => %{"playbooks" => playbooks},
      "verification" => %{
        "dev_server" => %{"start_cmd" => "mix phx.server", "health_check_url" => "http://127.0.0.1:${SYMPHONY_VERIFICATION_PORT}/health"}
      }
    }

    assert {:ok, settings} = Schema.parse(config)
    settings
  end

  test "the preview of a macos_app repo names the QA root, the fixtures copy and how light and dark are switched by the runner's names" do
    prompt = preview!(%{playbooks: %{macos_app: @macos_app}})
    contract = QaModeContract.app_contract()

    assert prompt =~ @heading
    assert contract.qa_root_env == "SYMPHONY_BAR_QA_ROOT"
    assert contract.api_requests_log == "api-requests.jsonl"
    assert contract.api_reads_log == "api-reads.jsonl"
    assert prompt =~ "- `#{contract.qa_root_env}`: the QA root, the app's run directory in the sandbox."
    assert prompt =~ "`mcp__symphony__ui_requests` reads `#{contract.api_requests_log}` from the QA root."
    assert prompt =~ "The app logs its reads (GETs) to `#{contract.api_reads_log}` beside it"
    # The element report (TP-1677): the folder the app's QAMode.elementsFolder names, one file per process.
    assert contract.elements_folder == "elements"

    assert prompt =~
             "The app writes its element report (its named elements, their frames and its state) to `elements/<pid>.json` there, which `mcp__symphony__ui_look` reads with `app_report` and answers in px"

    swift = File.read!("macos/Sources/SymphonyBarCore/QAElementReport.swift")
    assert swift =~ ~s(public static let elementsFolder = "#{contract.elements_folder}")
    assert swift =~ ~s{appendingPathComponent("\\(pid).json")}
    # The cursor report (TP-1678): the folder the app's QAMode.cursorFolder names, one file per process.
    assert contract.cursor_folder == "cursor"
    assert prompt =~ "It writes the cursor it set at the pointer and the named element it set it for to `cursor/<pid>.json` there."
    cursor_swift = File.read!("macos/Sources/SymphonyBarCore/QACursorReport.swift")
    assert cursor_swift =~ ~s(public static let cursorFolder = "#{contract.cursor_folder}")
    assert cursor_swift =~ ~s{appendingPathComponent("\\(pid).json")}
    assert prompt =~ "- `#{contract.api_fixtures_env}`: read-only, set on a start with `api_fixtures`."
    assert prompt =~ "- Light and dark: QA switches the system's while the app runs (`mcp__symphony__ui_appearance`), and tells the app nothing."

    assert prompt =~
             "- Write what QA must read into the QA root (`$SYMPHONY_BAR_QA_ROOT`); read what the ticket committed from the fixtures copy (`$SYMPHONY_BAR_QA_API_FIXTURES`)."

    # It sits in the managed context, ahead of the repository's workflow.
    [managed, _workflow] = String.split(prompt, "You are working on `ABC-123`", parts: 2)
    assert managed =~ "Symphony runtime context:"
    assert managed =~ @heading
    refute prompt =~ ~r/\bqa_(?!verdict)[a-z_]+/
  end

  test "a repo without an app playbook gets no QA-mode section" do
    refute preview!(%{playbooks: %{}}) =~ @heading
    refute preview!(%{playbooks: %{macos_app: Map.put(@macos_app, "enabled", false)}}) =~ @heading
  end

  test "a PR run, and a run whose settings cannot be read, get no QA-mode section" do
    settings = settings!(%{"macos_app" => @macos_app})
    issue = %Issue{identifier: "MT-QA", title: "QA mode", state: "In Progress"}
    workflow = %{config: %{}, prompt: "Work on {{ issue.identifier }}", prompt_template: "Work on {{ issue.identifier }}"}

    build = fn opts -> PromptBuilder.build_prompt(issue, [workflow: workflow] ++ opts) end

    assert build.(settings: settings) =~ @heading
    refute build.(settings: settings, prompt_mode: :pr, pr_context: @pr) =~ @heading

    # A repository whose manifest has no macOS app gets none, though this host's settings name one for another.
    {:ok, website} =
      RepoManifest.parse(
        ~s(version: 7\nstatus: mapped\nfacts_hash: "0000000000000000"\ntoolchain: {host: linux}\nparts: [{id: site, kind: client, platforms: [web], paths: [src], delivery: deploy, source: package.json}]\n)
      )

    refute build.(settings: settings, repo_key: "site", read_manifest: fn "site" -> website end) =~ @heading
    assert build.(settings: settings, repo_key: "app", read_manifest: fn "app" -> :unreadable end) =~ @heading
    refute build.(settings: %{execution: %{harness: "claude"}}) =~ @heading
    refute build.(agent_kind: "claude", repo_key: "missing-repo") =~ @heading
  end

  test "a pass with no macos_app playbook gets no QA mode section" do
    # The `android_app` and `web` playbooks run on a host, through the `ui_*` tools.
    assert QaModeContract.section([%{kind: "cli"}, %{kind: "android_app"}]) == nil
    assert QaModeContract.section([%{kind: "cli"}, %{kind: "web"}]) == nil
  end
end
