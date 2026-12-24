defmodule SymphonyElixir.QaAgent.PromptTerms do
  @moduledoc """
  Builds Symphony's macOS QA prompt texts from their sources and from the one definition of each
  term they state (TP-1686): the step statuses (`SymphonyElixir.QaAgent.Steps.statuses/0`), the QA
  tools (the runner's `ui_*` tools, beside the ones Symphony serves itself) and the window
  sizes (the QA target in the playbook's settings, and each step's own setting).

  A source writes a term as a marker, filled when it is built:

  - `{{statuses}}`: the step statuses, as the list a step answers from;
  - `{{status:<word>}}`: one step status, refused when it is not in the list;
  - `{{tools}}`: the QA tools the runner serves, as the list a session has.
  - `{{tool:<name>}}` and `{{tool_family:<start>}}`: one of Symphony's tools, and a family of them
    (`{{tool_family:ui_}}`), refused when Symphony has none of the name. They stay markers in the
    built text: the harness of the run that reads the prompt spells them
    (`SymphonyElixir.ToolNames.fill_markers/2`), as a prompt names every tool.

  A text one platform alone needs stands between a line `{{for:<playbook> <playbook>}}` and a line
  `{{end}}`: it is kept in the prompt of those playbooks and left out of the others'.

  A marker `build!/4` is told to keep (`keep:`) stays in the text, for the caller to fill at run
  time (the QA target's size, say). Any other marker is refused.

  The built text is then checked, and `build!/4` raises with the prompt's name and the word:

  - every `qa_*` and `ui_*` name must be a tool the runner serves, a tool Symphony serves itself
    (`qa_verdict`), or an answer a QA tool gives (`codes/0`); a name ending in `*` (`ui_*`) must
    start at least one of them;
  - a prompt built for one playbook (`playbook_terms/1`) names no tool the platform's adapter
    declares `unsupported` in its `capabilities.json`, and `{{tools}}` lists none: a website's QA is
    never told to open the Mac's menu bar;
  - no window size (digits × digits) is written by hand: a size a prompt states comes from the QA
    target or the step's setting, which the text around the prompt renders. A quoted text (what the
    app shows, between double quotes) may hold one.

  `SymphonyElixir.QaAgent.StepPrompts` builds the step prompts with it,
  `SymphonyElixir.QaAgent.Selection` the playbooks that drive an app, and `SymphonyElixir.QaAgent`,
  `SymphonyElixir.QaAgent.Steps` and `SymphonyElixir.QaModeContract` every text they add around
  them that names a QA tool or a step status (the verdict rules, QA's jobs, the device rule, the
  follow-up for a missing verdict, the QA mode the runner gives the app), all at compile time, so a
  prompt that contradicts a definition does not compile.
  """

  alias SymphonyElixir.QaAgent.{Steps, Verdict}
  alias SymphonyElixir.RemoteRuns.QaProducts
  alias SymphonyElixir.Runner.UiTools
  alias SymphonyElixir.ToolNames
  alias SymphonyElixir.UiDriver.Registry

  # The platform each playbook that drives an app drives it on.
  @playbook_platforms %{"macos_app" => "macos", "android_app" => "android", "web" => "web"}

  # How a prompt asks for a variant of a tool that an adapter may lack.
  @variant_words %{
    "ui_look.app_report" => "app_report: true",
    "ui_look.crop" => ~s(target: "crop"),
    "ui_look.screen" => ~s(target: "screen"),
    "ui_scroll.edge" => ~s(to: "bottom")
  }

  # The answers a `ui_*` tool gives besides its result, which the prompts name for what a session
  # does when it sees one: a tool the product's adapter cannot run, and a host that lacks what the
  # adapter needs.
  @codes ~w(gap environment_fault)

  @marker ~r/\{\{([a-z_]+)(?::([a-z0-9_]+))?\}\}/
  @tool_marker ~r/\{\{(?:tool|tool_family):[a-z0-9_]+\}\}/
  @qa_name ~r/\bqa_[a-z0-9_]*\*?/
  @quoted ~r/"[^"]*"/
  @platform_block ~r/^\{\{for:([a-z_ ]+)\}\}\n(.*?)^\{\{end\}\}\n/ms
  @size ~r/\d+\s*×\s*\d+/u

  @type terms :: %{
          required(:tools) => [String.t()],
          required(:statuses) => [String.t()],
          required(:symphony_tools) => [String.t()],
          required(:codes) => [String.t()],
          optional(:tool_prefix) => String.t(),
          optional(:playbook) => String.t(),
          optional(:not_offered) => [String.t()]
        }

  @doc """
  The terms the built-in prompts are built from: the runner's `ui_*` tools
  (`SymphonyElixir.Runner.UiTools`), the step statuses, the tools Symphony serves and the codes.
  `overrides` replaces any of them (`Steps` gives its own statuses while it compiles).
  """
  @spec terms(keyword()) :: terms()
  def terms(overrides \\ []) do
    %{
      tools: Keyword.get_lazy(overrides, :tools, &UiTools.tool_names/0),
      statuses: Keyword.get_lazy(overrides, :statuses, &Steps.statuses/0),
      symphony_tools: Keyword.get_lazy(overrides, :symphony_tools, fn -> [Verdict.tool_name()] end),
      codes: Keyword.get(overrides, :codes, @codes)
    }
    |> Map.put(:tool_prefix, Keyword.get(overrides, :tool_prefix, "ui_"))
  end

  @doc """
  The terms of the prompts of playbook `kind`: the built-in ones, with the tools its platform's
  adapter does not offer (`not_offered`), which none of its prompts may name.
  """
  @spec playbook_terms(String.t()) :: terms()
  def playbook_terms(kind) do
    {:ok, %{name: adapter}} = @playbook_platforms |> Map.fetch!(kind) |> Registry.default_for()
    not_offered = for %{tool: tool, status: :unsupported} <- QaProducts.gaps(adapter), do: tool
    Map.merge(terms(), %{playbook: kind, not_offered: not_offered})
  end

  @doc "The answers a `ui_*` tool gives besides its result, which a prompt may name."
  @spec codes() :: [String.t()]
  def codes, do: @codes

  @doc """
  Builds the prompt `name` from `source` and `terms`: fills its markers (keeping the ones
  `opts[:keep]` names) and checks the result, raising `ArgumentError` naming the prompt and the
  word for a marker, a QA name or a window size the definitions do not allow.
  """
  @spec build!(String.t(), String.t(), terms(), keyword()) :: String.t()
  def build!(name, source, terms, opts \\ []) when is_binary(name) and is_binary(source) do
    keep = Keyword.get(opts, :keep, [])

    source
    |> keep_platform_blocks(name, terms)
    |> fill(name, terms, keep)
    |> check_offered!(name, terms)
    |> check_names!(name, terms)
    |> check_sizes!(name)
  end

  @doc "The step statuses, as a prompt lists them: `` `pass`, `fail` or `blocked` ``."
  @spec status_list([String.t()]) :: String.t()
  def status_list(statuses), do: or_list(statuses)

  defp keep_platform_blocks(source, name, terms) do
    kept =
      Regex.replace(@platform_block, source, fn _whole, kinds, text ->
        if terms[:playbook] in app_playbooks!(kinds, name), do: text, else: ""
      end)

    if kept =~ "{{for:", do: raise(ArgumentError, "#{name} opens a {{for:…}} text with no {{end}} line of its own"), else: kept
  end

  defp app_playbooks!(kinds, name) do
    kinds = String.split(kinds)

    case Enum.reject(kinds, &Map.has_key?(@playbook_platforms, &1)) do
      [] -> kinds
      [unknown | _] -> raise ArgumentError, "#{name} has a text for `#{unknown}`, which is not a playbook that drives an app"
    end
  end

  defp check_offered!(text, name, terms) do
    case Enum.find(Map.get(terms, :not_offered, []), &names_tool?(text, &1)) do
      nil ->
        text

      tool ->
        raise ArgumentError,
              "#{name} names `#{tool}` to the `#{terms.playbook}` playbook, whose adapter does not offer it: keep that text for the playbooks that have it, between {{for:…}} and {{end}}"
    end
  end

  defp names_tool?(text, tool) do
    if String.contains?(tool, "."),
      do: Map.has_key?(@variant_words, tool) and text =~ Map.fetch!(@variant_words, tool),
      else: text =~ ToolNames.marker(tool)
  end

  defp fill(source, name, terms, keep) do
    Regex.replace(@marker, source, fn whole, marker, word -> marker(marker, word, whole, name, terms, keep) end)
  end

  defp marker("statuses", "", _whole, _name, terms, _keep), do: or_list(terms.statuses)
  defp marker("tools", "", _whole, _name, terms, _keep), do: Enum.map_join(terms.tools -- Map.get(terms, :not_offered, []), ", ", &"`#{tool_marker(&1)}`")

  # A tool, or a family of them, stays a marker: the run's harness spells it when the prompt is
  # given to its agent (`SymphonyElixir.ToolNames.fill_markers/2`).
  defp marker(kind, word, whole, name, _terms, _keep) when kind in ["tool", "tool_family"] do
    if ToolNames.marker_names_tool?(kind, word), do: whole, else: raise(ArgumentError, "#{name} has the marker #{whole}, which names no tool of Symphony's")
  end

  defp marker("status", word, _whole, name, terms, _keep) when word != "" do
    if word in terms.statuses,
      do: "`#{word}`",
      else: raise(ArgumentError, "#{name} gives the step status `#{word}`, which is not one of #{or_list(terms.statuses)}")
  end

  defp marker(marker, "", whole, name, _terms, keep) do
    if marker in keep, do: whole, else: raise(ArgumentError, "#{name} has the marker #{whole}, which names no term")
  end

  defp marker(_marker, _word, whole, name, _terms, _keep), do: raise(ArgumentError, "#{name} has the marker #{whole}, which names no term")

  # A tool the runner serves that Symphony's list holds is listed as its marker; a test's own tool, as it is named.
  defp tool_marker(tool), do: if(ToolNames.tool?(tool), do: ToolNames.marker(tool), else: tool)

  defp check_names!(text, name, terms) do
    known = terms.tools ++ terms.symphony_tools ++ terms.codes

    # A tool's marker was checked as it was kept (`marker/6`).
    case @tool_marker |> Regex.replace(text, "") |> tool_words(terms) |> Enum.uniq() |> Enum.reject(&known_name?(&1, known)) do
      [] ->
        text

      [unknown | _] ->
        raise ArgumentError,
              "#{name} names `#{unknown}`, which is not a QA tool the runner serves (#{Enum.join(terms.tools, ", ")}), " <>
                "a tool Symphony serves (#{Enum.join(terms.symphony_tools, ", ")}) or a code a QA tool answers with"
    end
  end

  defp tool_words(text, %{tool_prefix: prefix}) when prefix != "qa_" do
    tool_words(text, %{}) ++ (prefix |> Regex.escape() |> then(&Regex.compile!("\\b#{&1}[a-z0-9_]*\\*?")) |> Regex.scan(text) |> List.flatten())
  end

  defp tool_words(text, _terms), do: @qa_name |> Regex.scan(text) |> List.flatten()

  defp known_name?(word, known) do
    if String.ends_with?(word, "*"),
      do: Enum.any?(known, &String.starts_with?(&1, String.trim_trailing(word, "*"))),
      else: word in known
  end

  defp check_sizes!(text, name) do
    case Regex.run(@size, Regex.replace(@quoted, text, "")) do
      nil -> text
      [size] -> raise ArgumentError, "#{name} states the window size #{size} by hand: a size comes from the QA target or the step's setting"
    end
  end

  defp or_list([one]), do: "`#{one}`"

  defp or_list(words) do
    {init, [last]} = Enum.split(words, -1)
    Enum.map_join(init, ", ", &"`#{&1}`") <> " or `#{last}`"
  end
end
