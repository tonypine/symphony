defmodule SymphonyElixir.QaAgent.Selection do
  @moduledoc """
  Decides, without an agent, whether a PR head gets a QA pass and which playbooks
  the QA agent follows.

  The decision uses only the changed paths read on the repository's architecture map
  (`SymphonyElixir.RepoManifest.Reach`), the issue labels, the issue body and the ticket's plan:

  - a `qa:skip` label skips QA;
  - a `qa:<kind>` label always selects that playbook;
  - otherwise the change's reach on the map decides: QA covers every client the change reaches,
    one pass per client and platform it runs on (`passes`), each with every catalog that shows a
    reached part on that platform as its instrument. The playbook of a pass's platform is selected
    for it (`macos_app` for macOS, `android_app` for Android, `web` for the web, `cli` for a client
    on no platform), carrying its passes. A file of `auto_review.skip_globs` counts for nothing;
    so do test files and `shared` paths that reach no part (docs). A change reaching no client gets
    no QA (an internal refactor, say), and one reaching only a catalog gets the machine checks
    alone (it builds, its stories render), never a QA pass;
  - a playbook of a kind of the repository's own (`auto_review.playbooks.<kind>.paths`) is selected
    by its paths, the only paths that select one;
  - the `cli` playbook is also selected by a `## User walkthrough` section in the ticket, and the
    `macos_app` playbook when the plan sets a QA check it walks on its `live` server (`live/1`):
    the ticket asks for them;
  - a change the map cannot place (no manifest, or files an upgraded manifest's map owns no part
    of) runs every enabled playbook, naming why, rather than guessing.

  Built-in playbooks ship as `priv/qa_playbooks/<kind>.md`. `auto_review.playbooks`
  can turn a built-in off with `enabled: false` (a built-in has no `paths`: the map selects it), or add a new
  kind with `paths` and `prompt`. The text of each built-in playbook that drives an app is built at compile
  time by `SymphonyElixir.QaAgent.PromptTerms` (its statuses and QA tools from their one
  definition, no window size by hand); a repo's own `prompt` is used as it is.

  The repository's manifest says which of the built-in `macos_app`, `android_app` and `web`
  playbooks are on: the ones of the platforms its apps run on (a part with an `app` that is no
  catalog), whatever this host's settings hold for other repositories. A website never gets the
  instructions of a Mac app. The pass runs on a host, where that `app` is what is built and started,
  and the platform's adapter drives it through the `ui_*` tools.

  A repository with no manifest is read from the settings: `macos_app` is on when its config names
  the `build` command and the `app` bundle (relative to the repo root), `android_app` when it names
  the `build` command, and `web` when `verification.enabled` is on and `verification.dev_server`
  is configured (`dev_server?: true`).

  A repository whose manifest gives its macOS app a server to start first (`app.needs`,
  `SymphonyElixir.RepoManifest.macos_app_needs_server?/1`, passed as `live_server?: true`) carries
  the `macos_app` playbook with `live_server: true`: `ui_start_app` starts that server beside the
  app on a live pass. When `live/1` says the plan asks for the live server (it sets a
  QA check QA walks on the live server), a playbook with `live_server: true` is selected even for a
  diff outside its own paths, and `SymphonyElixir.QaPolicy` marks the pass `live: true`. No word in
  a ticket or a walkthrough and no changed path decides it.
  """

  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.QaAgent.PromptTerms
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Reach
  alias SymphonyElixir.Runner.QaEvidence
  alias SymphonyElixir.TicketJourney

  @skip_label "qa:skip"
  @live_label "qa:live"
  @fixture_label "qa:fixture"
  @label_prefix "qa:"
  @walkthrough_heading ~r/^\#{2,6}[ \t]*User walkthrough[ \t]*$/mi

  @source_root Path.expand(Path.join([__DIR__, "..", "..", "..", "priv", "qa_playbooks"]))
  @built_in_kinds ~w(cli macos_app android_app web)

  for kind <- @built_in_kinds do
    @external_resource Path.join(@source_root, kind <> ".md")
  end

  # The built-ins whose text is built from the prompt terms' definitions.
  @built_prompt_kinds ~w(macos_app android_app web)

  @built_in_prompts (for kind <- @built_in_kinds, into: %{} do
                       text = File.read!(Path.join(@source_root, kind <> ".md"))

                       if kind in @built_prompt_kinds,
                         do: {kind, PromptTerms.build!("priv/qa_playbooks/#{kind}.md", text, PromptTerms.playbook_terms(kind), keep: [QaEvidence.marker_name()])},
                         else: {kind, text}
                     end)

  # The platform each built-in playbook drives a pass on (`cli`: a client on no platform).
  @playbook_platforms %{"cli" => nil, "macos_app" => :macos, "android_app" => :android, "web" => :web}

  # Playbooks that need host-side settings before they can run, in a repository with no manifest.
  @required_settings %{"macos_app" => ["build", "app"], "android_app" => ["build"]}

  # Playbooks the ticket's `## User walkthrough` section selects.
  @walkthrough_kinds ["cli"]

  @type playbook :: %{
          required(:kind) => String.t(),
          required(:paths) => [String.t()],
          required(:prompt) => String.t(),
          optional(:build) => String.t(),
          optional(:app) => String.t(),
          optional(:scope) => :none,
          optional(:live_server) => true,
          optional(:live) => true,
          optional(:live_reason) => String.t(),
          optional(:passes) => [Reach.qa_pass()],
          optional(:unplaced) => true
        }
  @typedoc "The playbooks to run, with the reason when the map could not decide them, or why QA is skipped."
  @type decision :: {:run, [playbook()]} | {:run, [playbook()], String.t()} | {:skip, String.t()}

  @doc """
  Selects playbooks for `issue` given the PR's changed paths and `auto_review` config.
  `dev_server?: true` says `verification` is on and `verification.dev_server` is configured to run
  on this host, which the `web` playbook needs in a repository with no manifest;
  `dev_server_command?: true` says `verification.dev_server` is configured, so the reason names the
  switch or the server.
  `live_server?: true` says the repository's manifest gives its macOS app a server to start first.
  `manifest:` the repository's manifest at the head, which says the platforms its apps run on and
  whose map the change's reach is read on (nil: none, so every enabled playbook runs). A playbook selected for the passes the change reaches
  carries them (`passes`); one a label or the ticket selected carries those of its platform the
  change reaches, none when it reaches none. When the map could not place the change (no manifest,
  or files no part owns), every playbook it runs is marked `unplaced`: no pass of it says which
  clients the change reaches, so none of the plan's checks is routed by client or counted as not
  covered.
  """
  @spec decide(Issue.t(), [String.t()], map(), keyword()) :: decision()
  def decide(%Issue{} = issue, changed_paths, auto_review, opts \\ []) when is_list(changed_paths) do
    labels = issue |> Issue.label_names() |> Enum.map(&normalize_label/1)
    playbooks = playbooks(auto_review, opts)
    reach = trace_reach(changed_paths, auto_review, Keyword.get(opts, :manifest))

    cond do
      @skip_label in labels ->
        {:skip, "the issue has the `qa:skip` label"}

      (labelled = labelled_playbooks(playbooks, labels)) != [] ->
        {:run, labelled |> Enum.map(&with_passes(&1, if(reach, do: reach.qa_passes, else: []))) |> unplaced_unless(placed?(reach))}

      true ->
        decide_by_paths(issue, changed_paths, auto_review, opts)
    end
  end

  @doc """
  The part of `decide/4` that reads the changed paths alone, with no label of the ticket: whether a
  change to `changed_paths` reaches a client a playbook drives. A fix pushed after a QA pass is decided
  by it (`SymphonyElixir.QaPolicy.fix_decision/3`): a `qa:web` label asks for a pass of the ticket's
  change, and says nothing of what a later fix touched.
  """
  @spec decide_by_paths(Issue.t(), [String.t()], map(), keyword()) :: decision()
  def decide_by_paths(%Issue{} = issue, changed_paths, auto_review, opts) do
    playbooks = playbooks(auto_review, opts)
    skip_globs = skip_globs(auto_review)
    paths = Enum.reject(changed_paths, &skipped?(&1, skip_globs))
    reach = trace_reach(changed_paths, auto_review, Keyword.get(opts, :manifest))

    cond do
      changed_paths == [] ->
        {:skip, "the PR changes no files"}

      paths == [] ->
        {:skip, "the PR only changes `auto_review.skip_globs` paths"}

      is_nil(reach) ->
        {:run, unplaced(playbooks), "the repository has no manifest whose map says what the change reaches, so every enabled playbook runs"}

      true ->
        decide_by_reach(playbooks, issue, paths, reach, Keyword.get(opts, :manifest))
    end
  end

  defp decide_by_reach(playbooks, issue, paths, reach, manifest) do
    cond do
      reach.unowned_files != [] ->
        {:run, unplaced(playbooks), unowned_reason(reach.unowned_files, manifest)}

      reach.parts == [] and not Enum.any?(playbooks, &reached?(&1, paths)) ->
        {:skip, unreached_reason(reach)}

      (triggered = triggered_playbooks(playbooks, issue, paths, reach.qa_passes)) != [] ->
        {:run, triggered}

      true ->
        {:skip, unreached_reason(reach)}
    end
  end

  @unowned_shown 5

  # A manifest written as v7 has an owner for every file a push adds or changes
  # (`SymphonyElixir.AgentTools.GitHub`), so this is mostly an older one's, which has no place to say one.
  defp unowned_reason(files, %RepoManifest{raw: raw}) do
    {shown, rest} = Enum.split(files, @unowned_shown)
    more = if rest == [], do: "", else: " and #{length(rest)} more"
    owns_none = "the manifest's map owns no part of #{Enum.join(shown, ", ")}#{more}, so Symphony cannot say what the change reaches and every enabled playbook runs"

    case raw do
      %{"upgraded_from" => version} -> owns_none <> " (the manifest is version #{version}, which cannot say who owns a file: written as version 7, it can)"
      _written_as_a_map -> owns_none
    end
  end

  @doc "Marks `playbooks` as run for a change the map could not place (see `decide/4`)."
  @spec unplaced([playbook()]) :: [playbook()]
  def unplaced(playbooks), do: Enum.map(playbooks, &Map.put(&1, :unplaced, true))

  @doc "Whether one of `playbooks` runs for a change the map could not place."
  @spec unplaced?([playbook()]) :: boolean()
  def unplaced?(playbooks), do: Enum.any?(playbooks, &Map.get(&1, :unplaced, false))

  defp placed?(%Reach{unowned_files: []}), do: true
  defp placed?(_none_or_unowned), do: false

  defp unplaced_unless(playbooks, true = _placed), do: playbooks
  defp unplaced_unless(playbooks, false), do: unplaced(playbooks)

  @doc """
  What the change to `changed_paths` reaches on `manifest`'s map, as `decide/4` reads it: the paths
  of `auto_review.skip_globs` count for nothing. Nil with no manifest.
  """
  @spec trace_reach([String.t()], map(), RepoManifest.t() | nil) :: Reach.t() | nil
  def trace_reach(_changed_paths, _auto_review, nil), do: nil

  def trace_reach(changed_paths, auto_review, %RepoManifest{} = manifest) do
    skip_globs = skip_globs(auto_review)
    Reach.trace(manifest, Enum.reject(changed_paths, &skipped?(&1, skip_globs)))
  end

  defp skip_globs(auto_review), do: Map.get(auto_review, :skip_globs) || []
  defp skipped?(path, skip_globs), do: Enum.any?(skip_globs, &glob_match?(path, &1))

  # Why nothing runs: the change reaches no client, only a catalog, or clients whose playbook is off.
  defp unreached_reason(%Reach{qa_passes: [_ | _] = passes}) do
    "the change reaches #{Enum.map_join(passes, ", ", &pass_name/1)}, and no enabled QA playbook drives #{if length(passes) == 1, do: "it", else: "them"}"
  end

  defp unreached_reason(%Reach{parts: parts} = reach) do
    catalogs = reach.catalogs

    cond do
      parts == [] ->
        "the change reaches no part of the map (docs, tests or paths shared by none), so no client gets a QA pass"

      catalogs != [] and catalogs == parts ->
        "the change reaches only the catalog #{Enum.join(catalogs, ", ")}: the machine checks prove it builds and its stories render, and no client gets a QA pass"

      true ->
        "the change reaches #{Enum.join(parts, ", ")} and no client, so no client gets a QA pass"
    end
  end

  @doc "A QA pass as the person reads it: its client and the platform it is driven on; nil for the pass of the playbooks that name none."
  @spec pass_name(Reach.qa_pass() | %{part: String.t(), platform: String.t() | nil} | nil) :: String.t()
  def pass_name(nil), do: "the other playbooks"
  def pass_name(%{part: part, platform: nil}), do: part
  def pass_name(%{part: part, platform: platform}), do: "#{part} on #{platform}"

  @doc """
  Whether a `macos_app` playbook's `live` server runs for this ticket's QA pass, and why. The plan
  decides: the pass is live when a QA check QA still walks (not waived, no recorded test proves it)
  is set to the live server (its `setting.source` is `live`; `SymphonyElixir.TicketJourney.live_checks/1`),
  whatever its text says, and the reason names those checks. No word in a step and no changed path
  makes a pass live. A plan whose QA checks carry no setting (written before settings), and a ticket
  with no plan, get fixtures only. A `qa:live` label makes it run and a `qa:fixture` label never
  does; `qa:fixture` wins over `qa:live`.
  """
  @spec live(Issue.t()) :: {boolean(), String.t()}
  def live(%Issue{} = issue) do
    labels = issue |> Issue.label_names() |> Enum.map(&normalize_label/1)

    cond do
      @fixture_label in labels -> {false, "the issue has the `#{@fixture_label}` label"}
      @live_label in labels -> {true, "the issue has the `#{@live_label}` label"}
      (ids = TicketJourney.live_checks(issue)) != [] -> {true, live_checks_reason(ids)}
      TicketJourney.groomed?(issue) -> {false, "no QA check of the plan that QA walks is set to the live server"}
      true -> {false, "the ticket has no plan, so no QA check is set to the live server"}
    end
  end

  defp live_checks_reason([id]), do: "the plan's QA check #{id} is set to the live server"
  defp live_checks_reason(ids), do: "the plan's QA checks #{Enum.join(ids, ", ")} are set to the live server"

  @doc "Whether a `qa:<kind>` label on the issue asks for the `kind` playbook."
  @spec labelled?(Issue.t(), String.t()) :: boolean()
  def labelled?(%Issue{} = issue, kind) do
    (@label_prefix <> kind) in Enum.map(Issue.label_names(issue), &normalize_label/1)
  end

  @doc "Whether the issue body has a `## User walkthrough` section, or its plan a QA check (`SymphonyElixir.TicketJourney`)."
  @spec user_walkthrough?(Issue.t()) :: boolean()
  def user_walkthrough?(issue), do: TicketJourney.walkthrough?(issue, &walkthrough_heading?/1)

  defp walkthrough_heading?(description), do: is_binary(description) and Regex.match?(@walkthrough_heading, description)

  @doc "Whether `path` matches the glob (`**` spans directories, `*` and `?` do not)."
  @spec glob_match?(String.t(), String.t()) :: boolean()
  def glob_match?(path, glob) when is_binary(path) and is_binary(glob) do
    Regex.match?(glob_regex(glob), path)
  end

  @doc """
  The enabled playbooks: built-ins with config overrides, plus config-defined kinds. The
  repository's `manifest:` says which app playbooks it has (see the moduledoc).
  """
  @spec playbooks(map(), keyword()) :: [playbook()]
  def playbooks(auto_review, opts \\ []) do
    {overrides, host} = playbook_inputs(auto_review, opts)

    overrides
    |> kinds()
    |> Enum.flat_map(fn kind ->
      override = override(overrides, kind)
      if off_reason(kind, override, host), do: [], else: [build_playbook(kind, override, host)]
    end)
  end

  @doc """
  The playbooks that are off, each with why: `enabled: false`, or a setting it needs
  that the repo's `WORKFLOW.md` or the host's `symphony.yml` does not set, or a platform none of the
  repository's apps runs on.
  """
  @spec unavailable(map(), keyword()) :: [{String.t(), String.t()}]
  def unavailable(auto_review, opts \\ []) do
    {overrides, host} = playbook_inputs(auto_review, opts)

    overrides
    |> kinds()
    |> Enum.flat_map(fn kind ->
      case off_reason(kind, override(overrides, kind), host) do
        nil -> []
        reason -> [{kind, reason}]
      end
    end)
  end

  defp playbook_inputs(auto_review, opts) do
    dev_server? = Keyword.get(opts, :dev_server?, false)

    host = %{
      dev_server?: dev_server?,
      dev_server_command?: Keyword.get(opts, :dev_server_command?, dev_server?),
      live_server?: Keyword.get(opts, :live_server?, false),
      app_platforms: opts |> Keyword.get(:manifest) |> app_platforms()
    }

    {stringify_keys(Map.get(auto_review, :playbooks) || %{}), host}
  end

  # The platforms the repository's apps run on, from its manifest; nil with no manifest to say.
  defp app_platforms(nil), do: nil

  defp app_platforms(%RepoManifest{} = manifest) do
    apps = for %{kind: kind, app: %{}, name: name} when kind != :catalog <- manifest.products, do: name
    for %{id: id, platforms: platforms} <- manifest.parts, id in apps, platform <- platforms, uniq: true, do: platform
  end

  defp kinds(overrides) do
    custom_kinds =
      overrides
      |> Map.keys()
      |> Enum.reject(&(&1 in @built_in_kinds))
      |> Enum.sort()

    @built_in_kinds ++ custom_kinds
  end

  defp override(overrides, kind) do
    case Map.get(overrides, kind) do
      override when is_map(override) -> stringify_keys(override)
      _unset -> %{}
    end
  end

  defp build_playbook(kind, override, host) do
    playbook = %{kind: kind, paths: paths(kind, override), prompt: prompt(kind, override)}
    put_host_settings(playbook, kind, override, host)
  end

  defp prompt(kind, override), do: string_value(Map.get(override, "prompt")) || Map.get(@built_in_prompts, kind)
  # Only a repository's own kind is selected by paths; a built-in's reach comes from the map.
  defp paths(kind, _override) when kind in @built_in_kinds, do: []
  defp paths(_kind, override), do: string_list(Map.get(override, "paths")) || []

  defp off_reason(kind, override, host) do
    platform = Map.get(@playbook_platforms, kind)

    cond do
      Map.get(override, "enabled") == false ->
        "`enabled: false`"

      is_nil(prompt(kind, override)) ->
        "no `prompt`"

      platform != nil and host.app_platforms != nil ->
        if platform not in host.app_platforms, do: "the repository's manifest has no app on #{platform}"

      (missing = missing_settings(kind, override) ++ missing_dev_server(kind, override, host)) != [] ->
        "needs " <> Enum.map_join(missing, ", ", &"`#{&1}`")

      true ->
        nil
    end
  end

  defp missing_settings(kind, override) do
    for key <- Map.get(@required_settings, kind, []), is_nil(string_value(Map.get(override, key))), do: "auto_review.playbooks.#{kind}.#{key}"
  end

  # The `web` playbook has the project's server, which `verification.enabled` and
  # `verification.dev_server` turn on.
  defp missing_dev_server("web", _override, host) do
    cond do
      not host.dev_server_command? -> ["verification.dev_server"]
      host.dev_server? -> []
      true -> ["verification.enabled"]
    end
  end

  defp missing_dev_server(_kind, _override, _host), do: []

  defp put_host_settings(playbook, "macos_app", override, host) do
    playbook = put_named(playbook, override, build: "build", app: "app")

    if host.live_server?, do: Map.put(playbook, :live_server, true), else: playbook
  end

  defp put_host_settings(playbook, "android_app", override, _host), do: put_named(playbook, override, build: "build")

  defp put_host_settings(playbook, _kind, _override, _host), do: playbook

  # A repository whose manifest names its app needs none of these settings, so one may be absent.
  defp put_named(playbook, override, settings) do
    for {key, name} <- settings, value = string_value(Map.get(override, name)), into: playbook, do: {key, value}
  end

  defp labelled_playbooks(playbooks, labels) do
    Enum.filter(playbooks, &((@label_prefix <> &1.kind) in labels))
  end

  # A built-in playbook is selected by the passes of its platform the change reaches, or by the
  # ticket (a walkthrough for `cli`, the plan's live server for `macos_app`); a repository's own
  # kind by its paths.
  defp triggered_playbooks(playbooks, issue, paths, passes) do
    walkthrough? = user_walkthrough?(issue)

    for playbook <- playbooks,
        playbook = with_passes(playbook, passes),
        reached?(playbook, paths) or (walkthrough? and playbook.kind in @walkthrough_kinds) or live_server_runs?(playbook, issue),
        do: playbook
  end

  defp reached?(%{kind: kind, passes: passes}, _paths) when is_map_key(@playbook_platforms, kind), do: passes != []
  defp reached?(%{paths: globs}, paths), do: Enum.any?(paths, fn path -> Enum.any?(globs, &glob_match?(path, &1)) end)

  # A built-in playbook carries the reached passes on its platform; a repository's own kind none.
  defp with_passes(%{kind: kind} = playbook, passes) when is_map_key(@playbook_platforms, kind) do
    platform = Map.fetch!(@playbook_platforms, kind)
    Map.put(playbook, :passes, Enum.filter(passes, &(&1.platform == platform)))
  end

  defp with_passes(playbook, _passes), do: playbook

  # A `macos_app` playbook whose live server the plan asks for is selected for a diff outside its paths too.
  defp live_server_runs?(%{live_server: _live_server}, issue), do: elem(live(issue), 0)
  defp live_server_runs?(_playbook, _issue), do: false

  defp glob_regex(glob) do
    body =
      ~r/\*\*\/|\*\*|\*|\?|[^*?]+/
      |> Regex.scan(glob)
      |> Enum.map_join(fn
        ["**/"] -> "(?:.*/)?"
        ["**"] -> ".*"
        ["*"] -> "[^/]*"
        ["?"] -> "[^/]"
        [literal] -> Regex.escape(literal)
      end)

    Regex.compile!("\\A" <> body <> "\\z")
  end

  defp normalize_label(label), do: label |> String.trim() |> String.downcase()

  defp stringify_keys(map) when is_map(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp string_value(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp string_value(_value), do: nil

  defp string_list(values) when is_list(values), do: Enum.filter(values, &is_binary/1)
  defp string_list(_values), do: nil
end
