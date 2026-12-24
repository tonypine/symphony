defmodule SymphonyElixir.QaAgent.StepPrompts do
  @moduledoc """
  Symphony's own prompts for the agent steps of a stepped QA pass (`SymphonyElixir.QaAgent.Steps`),
  one file per step id: `priv/qa_steps/app/<step id>.md` for every playbook that drives an app
  (`app_kinds/0`), with what one platform alone needs marked in it, and `priv/qa_steps/cli/` for the command line. A QA
  playbook's step list in `symphony.yml` (`phases.qa.playbooks.<kind>.steps`) takes the file of an
  orchestrated step that names no `prompt` of its own, and the playbook's default list
  (`SymphonyElixir.Config.Schema.Phases.default_qa_steps/1`) takes all of them.

  Each prompt carries only the rules of the playbook (`priv/qa_playbooks/<kind>.md`) its step needs;
  the playbook itself stays whole for a pass that is one agent session. The rules that name a screen
  (the element names, its fixtures, stand-ins and what each one shows) go to the plan alone, which
  passes on what applies in each step's brief (`screen_rules/1`).

  The app's prompts are built at compile time by `SymphonyElixir.QaAgent.PromptTerms`: their
  step statuses come from `SymphonyElixir.QaAgent.Steps.statuses/0` and the QA tools they list from
  the runner's `SymphonyElixir.Runner.UiTools`, and none writes a window size: the QA target and each step's
  setting are stated by the text Symphony adds around them (`SymphonyElixir.QaAgent.prompt_parts/3`
  and `SymphonyElixir.QaAgent.Steps`). A prompt that names a QA tool the runner does not serve or
  the playbook's platform does not offer, a
  status outside the list or a size by hand does not compile.
  """

  alias SymphonyElixir.QaAgent.PromptTerms
  alias SymphonyElixir.Runner.QaEvidence

  @source_root Path.expand(Path.join([__DIR__, "..", "..", "..", "priv", "qa_steps"]))
  @files Path.wildcard(Path.join([@source_root, "*", "*.md"]))

  for file <- @files do
    @external_resource file
  end

  # The playbooks that drive an app: one step list and one set of prompts for all of them.
  @app_kinds ~w(macos_app web android_app)

  @prompts (for file <- @files do
              folder = file |> Path.dirname() |> Path.basename()
              id = Path.basename(file, ".md")
              text = File.read!(file)
              name = Path.relative_to(file, Path.dirname(Path.dirname(@source_root)))
              build = &PromptTerms.build!(name, text, PromptTerms.playbook_terms(&1), keep: [QaEvidence.marker_name()])

              # The app's prompts are built once for each playbook that drives one: each names its own
              # platform's tools alone.
              if folder == "app", do: Map.new(@app_kinds, &{{&1, id}, build.(&1)}), else: %{{folder, id} => text}
            end)
           |> Enum.reduce(&Map.merge/2)

  # The plan's share of the `macos_app` playbook: from the element names ("QA names", which a Swift
  # test holds to the app's scheme) or, in a playbook without them, its servers and stand-ins,
  # through every screen's fixtures, up to the numbered procedure the steps split between them; and
  # the release pair.
  @names_start "QA names:"
  @screen_rules_start "Servers the app talks to"
  @screen_rules_end "QA does three things"
  @release_pair_start "After an update: the signed release pair."
  @release_pair_end "\n1. Start the app with `{{tool:ui_start_app}}`, "

  @doc "Symphony's prompt for step `id` of playbook `kind`'s list, or nil when it has none."
  @spec prompt(String.t(), String.t()) :: String.t() | nil
  def prompt(kind, id) when is_binary(kind) and is_binary(id), do: Map.get(@prompts, {kind, id})

  @doc "The playbook kinds that drive an app, whose passes walk one shared step list."
  @spec app_kinds() :: [String.t()]
  def app_kinds, do: @app_kinds

  # The appearances a playbook has every screen's design judged in, whatever the QA target's: the two its
  # `Design check` names. A playbook that is not here is judged at the target alone.
  @design_appearances %{"web" => ~w(light dark), "android_app" => ~w(light dark)}

  @doc "The appearances the playbooks of `job` have its design check judge, with the QA target's; none when they ask for the target's alone."
  @spec design_appearances(map()) :: [String.t()]
  def design_appearances(job) do
    case job |> Map.get(:playbooks, []) |> Enum.flat_map(&Map.get(@design_appearances, Map.get(&1, :kind), [])) do
      [] -> []
      asked -> Enum.uniq(asked ++ List.wrap(job[:qa_target][:appearance]))
    end
  end

  @doc """
  The screen rules of an app's playbook text `playbook` (for `macos_app`, the element names, the servers and
  stand-ins, the fixtures and what each screen shows, and the signed release pair), which only the
  plan reads.
  A playbook whose text lacks the sections (`web`, `android_app`, one a repo replaced) is given whole.
  """
  @spec screen_rules(String.t()) :: String.t()
  def screen_rules(playbook) when is_binary(playbook) do
    screens =
      between(playbook, @names_start, @screen_rules_end) ||
        between(playbook, @screen_rules_start, @screen_rules_end)

    case {screens, between(playbook, @release_pair_start, @release_pair_end)} do
      {nil, _pair} -> playbook
      {screens, nil} -> screens
      {screens, pair} -> screens <> "\n\n" <> pair
    end
  end

  defp between(text, start, stop) do
    with [_before, rest] <- String.split(text, start, parts: 2),
         [inside, _after] <- String.split(rest, stop, parts: 2) do
      String.trim(start <> inside)
    else
      _missing -> nil
    end
  end
end
