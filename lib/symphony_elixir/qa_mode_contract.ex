defmodule SymphonyElixir.QaModeContract do
  @moduledoc """
  Renders "QA mode, what the runner gives the app": the short section an app repository's
  implementation, rework and QA runs get when its workflow enables the `macos_app` playbook, so a
  QA-mode change is written against the QA-mode contract the app keeps (TP-1346).

  The names come from `app_contract/0` and the QA tools' names (`SymphonyElixir.QaAgent.PromptTerms`).
  """

  alias SymphonyElixir.QaAgent.PromptTerms

  @typedoc "What QA mode gives the app it starts, by the names it uses."
  @type app_contract :: %{
          qa_root_env: String.t(),
          api_fixtures_env: String.t(),
          api_requests_log: String.t(),
          api_reads_log: String.t(),
          elements_folder: String.t(),
          cursor_folder: String.t()
        }

  @heading "QA mode, what the runner gives the app:"
  # The markers the macOS lines keep, each filled from the contract field it names.
  @contract_fields %{
    "root_env" => :qa_root_env,
    "api_requests_log" => :api_requests_log,
    "api_reads_log" => :api_reads_log,
    "elements_folder" => :elements_folder,
    "cursor_folder" => :cursor_folder,
    "api_fixtures_env" => :api_fixtures_env
  }
  @contract_markers Map.keys(@contract_fields)

  @doc """
  The QA-mode contract kept with the app: the variable naming the QA root (where the app logs its
  moves to `api_requests_log` and its reads to `api_reads_log`), the one naming the read-only copy
  of the `api_fixtures` directory, the folder under the QA root the app writes its element report into (`elements_folder`, `<pid>.json` in it), and the
  one it writes its cursor report into (`cursor_folder`).
  """
  @spec app_contract() :: app_contract()
  def app_contract do
    %{
      qa_root_env: "SYMPHONY_BAR_QA_ROOT",
      api_fixtures_env: "SYMPHONY_BAR_QA_API_FIXTURES",
      api_requests_log: "api-requests.jsonl",
      api_reads_log: "api-reads.jsonl",
      elements_folder: "elements",
      cursor_folder: "cursor"
    }
  end

  @doc """
  The section for the enabled `playbooks` (`SymphonyElixir.QaAgent.Selection.playbooks/2`), or
  `nil` when none of them is `macos_app`.
  """
  @spec section([map()]) :: String.t() | nil
  def section(playbooks) when is_list(playbooks) do
    lines =
      Enum.flat_map(playbooks, fn
        %{kind: "macos_app"} = playbook -> macos_lines(playbook)
        _other -> []
      end)

    if lines == [], do: nil, else: Enum.join([@heading, "" | lines], "\n")
  end

  # The macOS lines, built from the runner's QA tools (`PromptTerms`) at compile time, so a tool the
  # runner drops fails the build; the contract's names are filled at run time.
  @macos_lines Enum.map(
                 [
                   "- `{{root_env}}`: the QA root, the app's run directory in the sandbox. The app keeps its settings and secrets there, and every file the runner reads from the app goes there: `{{tool:ui_requests}}` reads `{{api_requests_log}}` from the QA root. The app logs its reads (GETs) to `{{api_reads_log}}` beside it, and the tool returns both. The app writes its element report (its named elements, their frames and its state) to `{{elements_folder}}/<pid>.json` there, which `{{tool:ui_look}}` reads with `app_report` and answers in px. It writes the cursor it set at the pointer and the named element it set it for to `{{cursor_folder}}/<pid>.json` there.",
                   "- `{{api_fixtures_env}}`: read-only, set on a start with `api_fixtures`. It names a copy in the sandbox of the fixture directory the ticket committed; the app reads Symphony's API answers from it and never writes there.",
                   "- Light and dark: QA switches the system's while the app runs (`{{tool:ui_appearance}}`), and tells the app nothing. The app follows the system and draws itself again at once; a setting of its own that keeps one appearance is not set under a new QA root."
                 ],
                 &PromptTerms.build!("lib/symphony_elixir/qa_mode_contract.ex: the macOS QA mode", &1, PromptTerms.terms(), keep: @contract_markers)
               )

  defp macos_lines(_playbook) do
    contract = app_contract()

    fill = fn line ->
      Enum.reduce(@contract_fields, line, fn {marker, field}, text -> String.replace(text, "{{#{marker}}}", Map.fetch!(contract, field)) end)
    end

    Enum.map(@macos_lines, fill) ++
      ["- Write what QA must read into the QA root (`$#{contract.qa_root_env}`); read what the ticket committed from the fixtures copy (`$#{contract.api_fixtures_env}`)."]
  end
end
