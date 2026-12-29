defmodule SymphonyElixir.PhaseSteps.ToolRows do
  @moduledoc """
  How each tool call reads in a step's transcript, as a designed row, never as the tool's raw name,
  its arguments or its JSON.

  Two kinds of tool, kept apart:

    * Symphony's own tools (`symphony_entries/0`), which Symphony designed and runs: each has an
      icon (an SF Symbol name the app draws) and a phrase saying what Symphony did ("Ran the
      tests"), and the app draws them as "Symphony did this" (`symphony: true`). Every tool
      Symphony serves has an entry; its test fails for one that has none.
    * The agent's harness tools (`agent_tools/0`: Read, Edit, Bash…): a phrase from the call's
      input ("Read lib/app.ex", "Edited lib/app.ex · +12 −3", the agent's own description of a
      command). Any other tool reads as a neutral phrase that names no raw tool.

  A result says, at a glance, what came back (`summary/2`), read from the fields of the answer for
  Symphony's tools and from the harness's own counts for a search. A failed result says why with
  `SymphonyElixir.ToolErrorSentence` instead.
  """

  alias SymphonyElixir.Runner.SecretRedaction
  alias SymphonyElixir.ToolNames

  @typedoc "A call's row: the phrase, and for Symphony's tools the icon and `symphony: true`."
  @type row :: %{required(:phrase) => String.t(), optional(:icon) => String.t(), optional(:symphony) => true}

  @phrase_chars 200
  @agent_tools ~w(Read Edit MultiEdit Write NotebookEdit NotebookRead Grep Glob LS Bash BashOutput KillShell KillBash TodoWrite WebFetch WebSearch Task Agent Skill ExitPlanMode)

  @github "arrow.triangle.pull"
  @linear "text.bubble"
  @ticket "list.bullet.rectangle"
  @app "macwindow"
  @infrastructure "server.rack"

  @entries %{
    # Checks and tests
    "run_tests" => {"testtube.2", "Ran the tests"},
    "list_tests" => {"testtube.2", "Listed the tests"},
    "run_e2e_tests" => {"testtube.2", "Ran end-to-end tests"},
    "run_checks" => {"checkmark.seal", "Ran the checks"},
    "manifest_check" => {"doc.badge.gearshape", "Checked the manifest"},
    "manifest_write_entry" => {"doc.badge.gearshape", "Wrote an entry of the manifest"},
    # The code, as Symphony reads it
    "code_read" => {"doc.text.magnifyingglass", "Read the code"},
    "code_search" => {"magnifyingglass", "Searched the code"},
    # GitHub
    "github_get_pull_request" => {@github, "Read the pull request"},
    "github_create_pull_request" => {@github, "Opened the pull request"},
    "github_update_pull_request_body" => {@github, "Updated the pull request's description"},
    "github_merge_pull_request" => {@github, "Merged the pull request"},
    "github_add_pr_comment" => {@github, "Commented on the pull request"},
    "github_reply_to_review_comment" => {@github, "Replied to a review comment"},
    "github_list_pr_comments" => {@github, "Read the pull request's comments"},
    "github_list_pr_review_comments" => {@github, "Read the review comments"},
    "github_list_pr_reviews" => {@github, "Read the reviews"},
    "github_get_pr_checks" => {"checklist", "Read the pull request's checks"},
    "github_get_failed_run_log" => {"checklist", "Read the failed CI log"},
    "github_ci_log" => {"checklist", "Read the CI log"},
    "github_ci_runs" => {"checklist", "Read the CI runs"},
    "github_push_branch" => {"arrow.up.circle", "Pushed the branch"},
    "github_fetch_origin" => {"arrow.down.circle", "Fetched origin"},
    "github_sync_base" => {"arrow.triangle.merge", "Merged the base branch in"},
    # Linear
    "linear_add_comment" => {@linear, "Commented on the ticket"},
    "linear_write_review_brief" => {@linear, "Wrote the review brief"},
    "linear_update_comment" => {@linear, "Updated a comment"},
    "linear_delete_comment" => {@linear, "Deleted a comment"},
    "linear_update_state" => {"flag", "Moved the ticket"},
    "linear_add_blocked_by" => {"link", "Added a blocker"},
    "linear_create_subissue" => {"plus.square.on.square", "Filed a sub-ticket"},
    "linear_create_project_update" => {@linear, "Posted a project update"},
    "linear_create_document" => {"doc.text", "Wrote a document"},
    "linear_update_document" => {"doc.text", "Updated a document"},
    "linear_get_document" => {"doc.text", "Read a document"},
    "linear_attach_file" => {"paperclip", "Attached a file"},
    "linear_attach_url" => {"paperclip", "Attached a link"},
    "linear_update_issue_summary" => {@ticket, "Updated the ticket's summary"},
    "linear_record_walkthrough_proofs" => {"checkmark.circle", "Recorded the walkthrough's proofs"},
    "linear_request_human_action" => {"person.crop.circle.badge.questionmark", "Asked for a person"},
    "linear_withdraw_human_action" => {"person.crop.circle.badge.xmark", "Withdrew a request to a person"},
    # The ticket record
    "ticket_record" => {@ticket, "Recorded on the ticket"},
    "ticket_events" => {@ticket, "Read the ticket's record"},
    "ticket_plan" => {@ticket, "Read the plan"},
    "ticket_items" => {@ticket, "Read the items to answer"},
    "ticket_repo" => {@ticket, "Read the ticket's repository"},
    "review_verdict" => {"checkmark.seal.fill", "Gave the review's verdict"},
    "qa_verdict" => {"checkmark.seal.fill", "Gave the QA verdict"},
    # Services and runtimes
    "services" => {"gearshape.2", "Read the run's services"},
    "start_service" => {"gearshape.2", "Started a service"},
    "runtime_add" => {"shippingbox", "Added a runtime"},
    # Infrastructure
    "infrastructure_status" => {@infrastructure, "Read the infrastructure"},
    "infrastructure_list_hosts" => {@infrastructure, "Listed the hosts"},
    "infrastructure_get_environment" => {@infrastructure, "Read an environment"},
    "infrastructure_save_environment" => {@infrastructure, "Saved an environment"},
    # The app under QA
    "ui_start_app" => {@app, "Started the app"},
    "ui_stop_app" => {@app, "Stopped the app"},
    "ui_app_status" => {@app, "Checked the app"},
    "ui_relaunch" => {@app, "Relaunched the app"},
    "ui_install" => {@app, "Installed the app"},
    "ui_update_feed" => {@app, "Served an update"},
    "ui_open" => {@app, "Opened a screen"},
    "ui_places" => {"list.bullet", "Listed the app's places"},
    "ui_look" => {"eye", "Looked at the screen"},
    "ui_find" => {"scope", "Searched the screen"},
    "ui_read" => {"text.viewfinder", "Read the screen"},
    "ui_measure" => {"ruler", "Measured the screen"},
    "ui_wait_for" => {"hourglass", "Waited on the screen"},
    "ui_click" => {"cursorarrow.click", "Clicked"},
    "ui_hover" => {"cursorarrow", "Hovered"},
    "ui_drag" => {"hand.draw", "Dragged"},
    "ui_context_menu" => {"contextualmenu.and.cursorarrow", "Opened a context menu"},
    "ui_menu_bar" => {"menubar.rectangle", "Used the menu bar"},
    "ui_type" => {"keyboard", "Typed"},
    "ui_key" => {"keyboard", "Pressed a key"},
    "ui_scroll" => {"scroll", "Scrolled"},
    "ui_select" => {"filemenu.and.selection", "Chose an option"},
    "ui_tabs" => {"rectangle.stack", "Switched tabs"},
    "ui_dialog" => {"macwindow.badge.plus", "Answered a dialog"},
    "ui_resize" => {"arrow.up.left.and.arrow.down.right", "Resized the window"},
    "ui_appearance" => {"circle.lefthalf.filled", "Changed the appearance"},
    "ui_device" => {"iphone", "Chose a device"},
    "ui_catalog_list" => {"square.grid.2x2", "Listed the gallery"},
    "ui_catalog_draw" => {"square.grid.2x2", "Drew a gallery story"},
    "ui_requests" => {"network", "Read the app's requests"},
    "ui_logs" => {"text.alignleft", "Read the app's logs"},
    "ui_sample" => {"waveform.path.ecg", "Sampled the app"},
    "ui_write_workspace_file" => {"doc.badge.plus", "Wrote a file for the app"},
    "ui_keep_file" => {"tray.and.arrow.down", "Kept a file as evidence"},
    "ui_upload" => {"square.and.arrow.up", "Uploaded a file"}
  }

  @doc "Every Symphony tool's entry, by its name."
  @spec symphony_entries() :: %{String.t() => %{icon: String.t(), phrase: String.t()}}
  def symphony_entries, do: Map.new(@entries, fn {name, {icon, phrase}} -> {name, %{icon: icon, phrase: phrase}} end)

  @doc "The harness tools whose rows are designed from their input."
  @spec agent_tools() :: [String.t()]
  def agent_tools, do: @agent_tools

  @doc """
  The row of a call to `tool` with `input`: a Symphony tool by whichever name its harness
  spelled it (`SymphonyElixir.ToolNames.source_name/1`), a harness tool from its input, any other a neutral phrase.
  A path in the input reads relative to the git repository that holds it.
  """
  @spec row(String.t(), term()) :: row()
  def row(tool, input) do
    case symphony_entry(tool) do
      {icon, phrase} -> %{icon: icon, phrase: phrase, symphony: true}
      nil -> %{phrase: tool |> agent_phrase(if(is_map(input), do: input, else: %{})) |> bound()}
    end
  end

  defp symphony_entry(tool), do: Map.get(@entries, ToolNames.source_name(tool))

  defp agent_phrase("Read", input), do: "Read " <> path(input)
  defp agent_phrase("NotebookRead", input), do: "Read " <> path(input)
  defp agent_phrase("NotebookEdit", input), do: "Edited " <> path(input)

  defp agent_phrase("Edit", input),
    do: "Edited #{path(input)} · #{changed([input])}"

  defp agent_phrase("MultiEdit", input), do: "Edited #{path(input)} · #{changed(List.wrap(input["edits"]))}"
  defp agent_phrase("Write", input), do: "Wrote #{path(input)} · #{counted(line_count(input["content"]), "line")}"
  defp agent_phrase("Grep", input), do: "Searched for “#{input["pattern"]}”"
  defp agent_phrase("Glob", input), do: "Listed files matching “#{input["pattern"]}”"
  defp agent_phrase("LS", input), do: "Listed " <> path(input)
  defp agent_phrase("Bash", %{"description" => description}) when is_binary(description) and description != "", do: description
  defp agent_phrase("Bash", input), do: "Ran " <> command(input["command"])
  defp agent_phrase("BashOutput", _input), do: "Read a background command's output"
  defp agent_phrase(kill, _input) when kill in ["KillShell", "KillBash"], do: "Stopped a background command"
  defp agent_phrase("TodoWrite", _input), do: "Updated its plan"
  defp agent_phrase("WebFetch", input), do: "Read " <> host(input["url"])
  defp agent_phrase("WebSearch", input), do: "Searched the web for “#{input["query"]}”"
  defp agent_phrase(helper, input) when helper in ["Task", "Agent"], do: "Asked a helper to " <> lowercase_first(input["description"] || "help")
  defp agent_phrase("Skill", input), do: "Used the #{input["skill"] || input["command"] || "a"} skill"
  defp agent_phrase("ExitPlanMode", _input), do: "Finished its plan"

  defp agent_phrase("mcp__" <> rest, _input) do
    case String.split(rest, "__", parts: 2) do
      [server, name] -> "Used #{words(server)}: #{words(name)}"
      _other -> "Used a tool"
    end
  end

  defp agent_phrase(_tool, _input), do: "Used a tool"

  # The path a call names, relative to the repository holding it.
  defp path(input) do
    case Enum.find_value(~w(file_path notebook_path path), &non_empty(input[&1])) do
      nil -> "the workspace"
      path -> repo_relative(path)
    end
  end

  @doc "`path` relative to the git repository that holds it on this machine; as it is when none does."
  @spec repo_relative(String.t()) :: String.t()
  def repo_relative(path) do
    case Path.type(path) == :absolute && repo_root(Path.dirname(path)) do
      root when is_binary(root) -> Path.relative_to(path, root)
      _none -> path
    end
  end

  defp repo_root("/"), do: nil
  defp repo_root(dir), do: if(File.exists?(Path.join(dir, ".git")), do: dir, else: repo_root(Path.dirname(dir)))

  defp changed(edits) do
    {added, removed} =
      Enum.reduce(edits, {0, 0}, fn edit, {added, removed} ->
        {added + line_count(edit["new_string"]), removed + line_count(edit["old_string"])}
      end)

    "+#{added} −#{removed}"
  end

  defp line_count(text) when is_binary(text) and text != "", do: text |> String.trim_trailing("\n") |> String.split("\n") |> length()
  defp line_count(_text), do: 0

  # A command as a person reads it: its first line, a leading `cd …&&` dropped.
  defp command(command) when is_binary(command) do
    command |> String.split("\n", parts: 2) |> hd() |> String.replace(~r/\Acd\s+\S+\s*&&\s*/, "") |> String.trim()
  end

  defp command(_command), do: "a command"

  defp host(url) when is_binary(url), do: URI.parse(url).host || url
  defp host(_url), do: "a page"

  defp lowercase_first(<<first::utf8, rest::binary>>), do: String.downcase(<<first::utf8>>) <> rest
  defp lowercase_first(text), do: text

  defp words(name), do: name |> String.replace(["_", "-"], " ") |> String.downcase()

  defp non_empty(value) when is_binary(value) and value != "", do: value
  defp non_empty(_value), do: nil

  defp bound(text) do
    text = String.replace(text, ~r/\s+/, " ")
    if String.length(text) > @phrase_chars, do: SecretRedaction.first_characters(text, @phrase_chars - 1) <> "…", else: text
  end

  @doc """
  What `tool` answered, at a glance: for a Symphony tool from the fields of its answer `output` (its
  JSON), for a harness search from the count it gives; nil when the answer has nothing worth showing.
  """
  @spec summary(String.t() | nil, String.t() | nil) :: String.t() | nil
  def summary(tool, output) when is_binary(tool) and is_binary(output), do: source_summary(ToolNames.source_name(tool), output)
  def summary(_tool, _output), do: nil

  defp source_summary(search, output) when search in ["Grep", "Glob"] do
    cond do
      output =~ ~r/\ANo (files|matches) found/ -> "no matches"
      found = Regex.run(~r/\AFound (\d+) (file|match)/, output) -> counted(String.to_integer(Enum.at(found, 1)), Enum.at(found, 2))
      search == "Glob" -> output |> String.split("\n", trim: true) |> length() |> counted("file")
      true -> nil
    end
  end

  defp source_summary(name, output) do
    with true <- Map.has_key?(@entries, name),
         {:ok, %{} = fields} <- Jason.decode(output) do
      fields_summary(name, fields)
    else
      _other -> nil
    end
  end

  @doc """
  What Symphony's tool `tool` answered that a person may unfold under its row, one line each, read
  from the answer's fields: the tests that failed, the checks' findings. Empty when there is none:
  a Symphony tool's row never shows its raw answer.
  """
  @spec details(String.t() | nil, String.t() | nil) :: [String.t()]
  def details(tool, output) when is_binary(tool) and is_binary(output), do: source_details(ToolNames.source_name(tool), output)
  def details(_tool, _output), do: []

  defp source_details(name, output) when name in ["run_tests", "run_checks"] do
    case Jason.decode(output) do
      {:ok, %{} = fields} -> fields_details(name, fields)
      _other -> []
    end
  end

  defp source_details(_name, _output), do: []

  defp fields_details("run_tests", fields) do
    failures = for %{"test" => test} <- List.wrap(fields["failures"]), is_binary(test), do: test
    errors = for %{"reason" => reason} <- List.wrap(fields["errors"]), is_binary(reason), do: reason
    failures ++ errors ++ List.wrap(fields["more_failures"])
  end

  defp fields_details("run_checks", fields) do
    for %{"findings" => findings} <- List.wrap(fields["checks"]), finding <- List.wrap(findings), is_binary(finding), do: finding
  end

  defp fields_summary("run_tests", %{"ran" => false}), do: "no test reached a result"
  defp fields_summary("run_tests", %{"ran" => [], "passed_before" => files}) when is_list(files), do: "already passed in this round"

  defp fields_summary("run_tests", %{"passed" => passed, "failed" => failed}) when is_integer(passed) and is_integer(failed),
    do: if(failed > 0, do: "#{passed} passed, #{failed} failed", else: "#{passed} passed")

  defp fields_summary("run_checks", %{"checks" => []}), do: "nothing to check"

  defp fields_summary("run_checks", %{"checks" => checks}) when is_list(checks) do
    case Enum.count(checks, &(Map.get(&1, "result") == "findings")) do
      0 -> if Enum.all?(checks, &(&1["result"] == "not_run")), do: "nothing checked", else: "all clear"
      boxes -> counted(boxes, "check") <> " with findings"
    end
  end

  defp fields_summary("github_get_pull_request", %{"pull_request" => nil}), do: "none yet"
  defp fields_summary("github_" <> _read, %{"pull_request" => nil}), do: "no pull request yet"

  defp fields_summary(name, %{"number" => number} = fields) when name in ["github_get_pull_request", "github_create_pull_request"] and is_integer(number),
    do: Enum.join(["##{number}" | List.wrap(state(fields))], " · ")

  defp fields_summary("github_push_branch", %{"branch" => branch}) when is_binary(branch), do: branch
  defp fields_summary("ticket_record", %{"event" => %{"type" => type}}) when is_binary(type), do: String.replace(type, ".", " ")
  defp fields_summary("ticket_events", %{"events" => events}) when is_list(events), do: counted(length(events), "event")
  defp fields_summary("code_search", %{"matches" => matches}) when is_list(matches), do: counted(length(matches), "match")
  defp fields_summary("ui_find", %{"elements" => []}), do: "nothing matches"
  defp fields_summary("ui_find", %{"elements" => elements, "more" => true}) when is_list(elements), do: "more than " <> counted(length(elements), "element")
  defp fields_summary("ui_find", %{"elements" => elements}) when is_list(elements), do: counted(length(elements), "element")
  defp fields_summary(_name, _fields), do: nil

  defp state(%{"state" => state}) when is_binary(state), do: String.downcase(state)
  defp state(%{"draft" => true}), do: "draft"
  defp state(_fields), do: nil

  defp counted(1, noun), do: "1 #{noun}"
  defp counted(count, "match"), do: "#{count} matches"
  defp counted(count, noun), do: "#{count} #{noun}s"
end
