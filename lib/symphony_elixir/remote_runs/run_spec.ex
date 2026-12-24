defmodule SymphonyElixir.RemoteRuns.RunSpec do
  @moduledoc """
  What Symphony hands a runner in a remote sandbox to run a ticket or a pull request: the run's
  `subject`, the ticket and repository it works on, the run `kind` and its prompt and plan, the agent that runs it (`agent`: the harness,
  model and effort of the kind's `runs.<kind>` entry, `SymphonyElixir.Config.Runs`), the repository's manifest, the central step
  list for the kind (`SymphonyElixir.StepList`), the sandbox's limits, egress and internet access
  (`internet_access`: `"strict"`, only the egress allow list, or `"open"`, any host, the
  repository's `SymphonyElixir.Config.internet_access/1`), the image and
  runner tree it runs from, the dependency caches its lockfiles key, the UI adapters it drives apps with, the NAMES of the credentials the runner asks Symphony for, and the
  session to resume. It carries no secret: a credential's value is fetched by the runner, and the
  run token goes in the sandbox's environment (`SymphonyElixir.RemoteRuns.RunToken`). It names the
  host the run is placed on (`host_id`), whose command stream carries what Symphony sends the run,
  such as the answer to its question (`SymphonyElixir.RemoteRuns.RunQuestions`). It carries the
  Run API address the runner reports to (`api_url`) and what the walker reads of the ticket's past
  (`context`, `SymphonyElixir.RemoteRuns.TicketContext`), since the runner has none of Symphony's
  stores. It carries the ticket's grants of protected paths (`path_unlocks`,
  `SymphonyElixir.PathUnlock.for_run/2`), so the run's agent may edit them as a run on this Mac does,
  the files attached to it and to the tickets it is a part of (`ticket_files`,
  `SymphonyElixir.TicketFiles.for_run/1`), which the runner fetches by their SHA-256,
  and the changed answers a run before it never took (`corrections`,
  `SymphonyElixir.RemoteRuns.Control.corrections/2`), which its agent's first turn opens with.
  A ticket's run whose last run is gone while its question waited goes on at the question's
  step with its answer (`resume`, `resume/3`), and asks nothing again. It carries the name and
  email the run's commits are made with (`commit_identity`, `commit_identity/2`): a sandbox has
  no git identity of its own, and its runner writes this one into the clone's config.

  A run's `subject` is what it works for: a ticket (`{:ticket, issue_id}`) or a pull request with
  no ticket (`{:pull_request, %{repository, number, head_sha}}`: its GitHub repository as `gh`
  names it, its number and the head it was dispatched at). A pull request's run has no ticket: its
  `ticket` names the run's own ledger identity (`SymphonyElixir.PrRun.issue_id/2`, `PR-<number>`),
  which its events are recorded on, its context is empty (`TicketContext.empty/0`: the run has no
  ticket past), and its end is applied to the pull request, never to a ticket
  (`SymphonyElixir.RemoteRuns.FinishedPullRequestRun`). The run id, its token, its reports and its
  `run.finished` are keyed by the run, whatever its subject.

  A QA run (`kind` `qa`) walks the agent steps of `phases.qa` (`SymphonyElixir.PhaseSteps.steps/2`),
  or one delegated step, `qa_pass`, when it has none: its agent drives the products through the
  runner's `ui_*` tools and ends the pass with `qa_verdict`. Its `qa` is the pass's context, read
  when the guards before dispatch let it go (`SymphonyElixir.QaVerification`): the head the verdict
  binds to, the playbooks, the steps tests proved, and the steps no playbook of the pass can prove.
  Symphony applies the verdict with it once the run ends (`SymphonyElixir.RemoteRuns.QaPass`).

  The runner's reports (`SymphonyElixir.RemoteRuns.Report`) carry `protocol`; the engine accepts
  this one and the one before it (`accepted_protocols/0`).
  """

  alias SymphonyElixir.{BuildInfo, GitConfigCommands, PathUnlock, PhaseSteps, RepoManifest, RunKind, RunStore, StepList}
  alias SymphonyElixir.ClaudeCode.Release
  alias SymphonyElixir.Config.Schema.Phases
  alias SymphonyElixir.PhaseSteps.LocalSink
  alias SymphonyElixir.RemoteRuns.{Control, TicketContext}
  alias SymphonyElixir.Runner.AppServices
  alias SymphonyElixir.StepList.Step
  alias SymphonyElixir.TicketEvents
  alias SymphonyElixir.TicketFiles
  alias SymphonyElixir.TicketServices

  @protocol 1
  @default_commit_identity %{name: "Symphony AI", email: "symphony-ai@users.noreply.github.com"}
  @qa_pass_step %Step{
    id: "qa_pass",
    title: "QA pass",
    mode: "delegated",
    prompt: "Verify the change as the pass's prompt says, then record the verdict."
  }

  @enforce_keys [:run_id, :subject, :ticket, :repo, :kind, :manifest, :steps, :limits, :image, :runner_tree]
  # The spec is the one document a runner gets: each field is what it reads, sent as JSON.
  # credo:disable-for-next-line Credo.Check.Warning.StructFieldAmount
  defstruct protocol: @protocol,
            run_id: nil,
            subject: nil,
            ticket: nil,
            repo: nil,
            kind: nil,
            prompt: nil,
            plan: nil,
            agent: %{harness: nil, model: nil, effort: nil, base_url: nil},
            manifest: %{},
            steps: [],
            limits: %{},
            egress: [],
            internet_access: "strict",
            image: nil,
            runner_tree: nil,
            claude_code_version: nil,
            credentials: [],
            caches: [],
            app_service_images: [],
            services: [],
            adapters: [],
            browser_adapter: nil,
            session: %{resume_id: nil},
            resume: nil,
            saved_work: nil,
            path_unlocks: [],
            ticket_files: [],
            corrections: [],
            qa: nil,
            ci_failure: nil,
            host_id: nil,
            api_url: nil,
            commit_identity: @default_commit_identity,
            context: TicketContext.empty()

  @typedoc "What a run works for: a ticket, or a pull request with no ticket (see the moduledoc)."
  @type subject ::
          {:ticket, String.t()}
          | {:pull_request, %{repository: String.t(), number: pos_integer(), head_sha: String.t() | nil}}

  @type t :: %__MODULE__{
          protocol: pos_integer(),
          run_id: String.t(),
          subject: subject(),
          ticket: %{repo_key: String.t(), issue_id: String.t(), identifier: String.t()},
          repo: %{
            git_url: String.t(),
            base_commit: String.t() | nil,
            branch: String.t(),
            base_branch: String.t(),
            merge_base: boolean()
          },
          kind: RunKind.t() | :save_work,
          prompt: String.t() | nil,
          plan: map() | nil,
          agent: %{
            harness: String.t() | nil,
            model: String.t() | nil,
            effort: String.t() | nil,
            base_url: String.t() | nil
          },
          manifest: map(),
          steps: [map()],
          limits: %{
            required(:cpus) => pos_integer(),
            required(:memory_mb) => pos_integer(),
            optional(:memory_reservation_mb) => pos_integer()
          },
          egress: [String.t()],
          internet_access: String.t(),
          image: String.t() | nil,
          runner_tree: String.t() | nil,
          claude_code_version: String.t() | nil,
          credentials: [String.t()],
          caches: [%{path: String.t(), sha256: String.t()}],
          app_service_images: [String.t()],
          services: [AppServices.service()],
          adapters: [%{name: String.t(), tree: String.t() | nil, artifact: String.t() | nil}],
          browser_adapter: %{name: String.t(), tree: String.t() | nil, artifact: String.t() | nil} | nil,
          session: %{resume_id: String.t() | nil},
          resume: resume() | nil,
          saved_work: map() | nil,
          path_unlocks: [PathUnlock.grant()],
          ticket_files: [map()],
          corrections: [Control.answer()],
          qa: qa() | nil,
          ci_failure: map() | nil,
          host_id: String.t() | nil,
          api_url: String.t() | nil,
          commit_identity: commit_identity(),
          context: TicketContext.t()
        }

  @typedoc "The `user.name` and `user.email` a run's commits are made with."
  @type commit_identity :: %{name: String.t(), email: String.t()}

  @typedoc """
  A QA run's pass context: the head its verdict binds to, the PR and its branch, the playbooks' kinds and what
  their environments were, the report's pre-check lines (`SymphonyElixir.QaPreCheck.report_checks/1`)
  and what no playbook of the pass can prove (`unprovable`), the QA passes the change reaches that
  it drives (`passes`: a client, its platform and the catalogs that show it), the plan's QA checks
  no pass of the change drives the client of (`not_covered`), whether it is one of several passes
  combined into the ticket's verdict (`combined`); for a pass walked in steps, the pass
  (`stepped`, `SymphonyElixir.RemoteRuns.SteppedQa.pass/3`), which the runner walks in place of
  the steps of `phases.qa`.
  """
  @type qa :: %{
          optional(:epic_review) => boolean(),
          optional(:stepped) => %{String.t() => String.t()},
          optional(:passes) => [SymphonyElixir.RepoManifest.Reach.qa_pass()],
          optional(:not_covered) => [%{check_id: String.t(), part: String.t(), platform: String.t() | nil}],
          optional(:combined) => boolean(),
          head: String.t(),
          pr_url: String.t() | nil,
          pr_branch: String.t() | nil,
          playbooks: [String.t()],
          environments: String.t() | nil,
          checks: [map()],
          unprovable: %{unselected: [String.t()], dev_server_ruled_out: String.t() | nil}
        }

  @typedoc """
  Where a ticket's run goes on from the questions its run that is gone asked (`resume/3`): the step
  they paused (`entry_step`), the newest answer (`answer`, the one a machine step goes on by), the
  answers of every one answered, oldest first (`answers`), each as a run receives it
  (`SymphonyElixir.RemoteRuns.Control.answer_of/1`), the ids of the ones still open, which the run
  waits for before the step goes on (`awaiting`), and the agent session of the run that asked them
  (`session_id`, nil when it reported none).
  """
  @type resume :: %{
          entry_step: String.t(),
          answer: map(),
          answers: [map()],
          awaiting: [String.t()],
          session_id: String.t() | nil
        }

  @doc "The protocol version this engine speaks and puts in a spec."
  @spec protocol() :: pos_integer()
  def protocol, do: @protocol

  @doc "The protocol versions a report may carry: this one and the one before it."
  @spec accepted_protocols() :: [non_neg_integer()]
  def accepted_protocols, do: [@protocol, @protocol - 1]

  @doc """
  The spec of a run of `kind` (a coding kind) for `ticket` (`repo_key`, `issue_id`, `identifier`)
  in a repository with `manifest`. Options: `run_id`, `git_url`, `base_commit`, `branch`, `base_branch`
  (the repository's base, which the run's branch is compared with and merges into) and `limits`
  (`cpus`, `memory_mb`, and the part of it reserved, `memory_reservation_mb`, when the host's places are set) are required; `merge_base` (default false) tells the runner to merge
  `base_commit` into the branch it checked out (`SymphonyElixir.Runner.Prepare`). `runner_tree` defaults to this build's
  (`BuildInfo.runner_tree/0`), the runner release the host fetches from Symphony, `claude_code_version`
  to the pinned one (`SymphonyElixir.ClaudeCode.Release.version/0`), which the host fetches beside it, and `image` to
  this build's run image (`BuildInfo.run_image/0`), base tools only; a run on a macOS host has none
  (`image: nil`). `prompt`, `plan`, `agent` (the run's `harness`,
  `model` and `effort`, and `base_url`, the endpoint Claude Code reaches Anthropic at; anything else it carries is left out), `egress`, `internet_access` (default `"strict"`),
  `credentials` (names), `caches` (each lockfile's `path` and `sha256`,
  `SymphonyElixir.RemoteRuns.Lockfiles`), `adapters` (the names of the UI adapters its QA tools
  drive apps with, each carried with its tree and artifact in this build), `browser_adapter` (the name of
  the UI adapter whose headless browser its commands use, carried the same way: the host fetches it at
  the run's start, and it opens no tool), `commit_identity` (default
  `commit_identity/2`'s fallback), `resume_id`, `host_id` and `api_url` (the run's Run API address,
  `…/run-api/<run_id>`) are optional, and so are a CI Fix run's `ci_failure` (`SymphonyElixir.PhaseSteps.FailedCheck.read_for_host/3`), a QA run's `qa` (`t:qa/0`) and `qa_steps`
  (the steps of `phases.qa`, of which its agent steps are walked). `phase`, the ticket's phase now, tells the ticket context
  (`TicketContext.gather/3`, read from Symphony's stores) which interrupted run it may go on from.
  `subject` is the ticket's (`{:ticket, issue_id}`) unless it names a pull request, whose run reads
  no ticket context. `app_service_images` are the images of the app services the manifest's
  products start (`SymphonyElixir.Runner.AppServices.needed/1`) and of the services it declares
  (`declared/1`), as they are named there: the host's agent starts no other image for a
  pass, and adds no image of a registry other than Docker Hub that the spec does not name. `services`
  are the services attached to the ticket's runs (`SymphonyElixir.TicketServices.for_run/2`), which
  the runner starts before the walk; their images are named too.
  """
  @spec build(map(), RunKind.t(), RepoManifest.t(), keyword()) :: t()
  def build(%{repo_key: repo_key, issue_id: issue_id, identifier: identifier}, kind, %RepoManifest{} = manifest, opts) do
    runner_tree = Keyword.get_lazy(opts, :runner_tree, &BuildInfo.runner_tree/0)
    subject = Keyword.get(opts, :subject, {:ticket, issue_id})
    steps = steps(kind, manifest, opts)
    services = services(subject, manifest)
    ticket = %{repo_key: repo_key, issue_id: issue_id}
    resume = Keyword.get_lazy(opts, :resume, fn -> resume(subject, ticket, steps) end)

    %__MODULE__{
      run_id: Keyword.fetch!(opts, :run_id),
      subject: subject,
      ticket: %{repo_key: repo_key, issue_id: issue_id, identifier: identifier},
      repo: %{
        git_url: Keyword.fetch!(opts, :git_url),
        base_commit: Keyword.fetch!(opts, :base_commit),
        branch: Keyword.fetch!(opts, :branch),
        base_branch: Keyword.fetch!(opts, :base_branch),
        merge_base: Keyword.get(opts, :merge_base, false)
      },
      kind: kind,
      prompt: Keyword.get(opts, :prompt),
      plan: Keyword.get(opts, :plan),
      agent: Map.merge(%{harness: nil, model: nil, effort: nil, base_url: nil}, Map.take(Keyword.get(opts, :agent, %{}), [:harness, :model, :effort, :base_url])),
      manifest: manifest.raw,
      steps: Enum.map(steps, &encode_step/1),
      limits: Keyword.fetch!(opts, :limits),
      egress: Keyword.get(opts, :egress, []),
      internet_access: Keyword.get(opts, :internet_access, "strict"),
      image: Keyword.get_lazy(opts, :image, &BuildInfo.run_image/0),
      runner_tree: runner_tree,
      claude_code_version: Keyword.get_lazy(opts, :claude_code_version, &Release.version/0),
      credentials: Keyword.get(opts, :credentials, []),
      caches: Keyword.get(opts, :caches, []),
      app_service_images: (AppServices.needed(manifest) ++ AppServices.declared(manifest) ++ services) |> Enum.map(& &1.image) |> Enum.uniq(),
      services: services,
      adapters: opts |> Keyword.get(:adapters, []) |> Enum.map(&adapter/1),
      browser_adapter: opts |> Keyword.get(:browser_adapter) |> browser_adapter(),
      session: %{resume_id: Keyword.get(opts, :resume_id)},
      resume: resume,
      path_unlocks: Keyword.get_lazy(opts, :path_unlocks, fn -> PathUnlock.for_run(%{repo_key: repo_key, issue_id: issue_id, identifier: identifier}, Keyword.fetch!(opts, :run_id)) end),
      ticket_files: ticket_files(subject),
      corrections: corrections(subject, %{repo_key: repo_key, issue_id: issue_id}, kind, resume),
      qa: Keyword.get(opts, :qa),
      ci_failure: Keyword.get(opts, :ci_failure),
      host_id: Keyword.get(opts, :host_id),
      api_url: Keyword.get(opts, :api_url),
      commit_identity: Keyword.get(opts, :commit_identity, @default_commit_identity),
      context: context(subject, %{repo_key: repo_key, issue_id: issue_id}, kind, opts)
    }
  end

  @doc """
  The spec of a run that only saves the work of `ticket`'s sandbox on host `host_id` and ends
  (`SymphonyElixir.RemoteRuns.Dispatcher.save_work/3`): kind `save_work`, no steps, no agent. Its
  session is the one the ticket's last run reported, whose file the save carries. Options `run_id`,
  `api_url`, `base_branch`, `limits`, `image`, `runner_tree` and `claude_code_version` are required.
  """
  @spec build_save_work(%{repo_key: String.t(), issue_id: String.t(), identifier: String.t()}, String.t(), keyword()) ::
          t()
  def build_save_work(%{repo_key: repo_key, issue_id: issue_id, identifier: identifier}, host_id, opts) do
    api_url = Keyword.fetch!(opts, :api_url)

    %__MODULE__{
      run_id: Keyword.fetch!(opts, :run_id),
      subject: {:ticket, issue_id},
      ticket: %{repo_key: repo_key, issue_id: issue_id, identifier: identifier},
      repo: %{git_url: api_url <> "/git", base_commit: nil, branch: "auto/#{identifier}", base_branch: Keyword.fetch!(opts, :base_branch), merge_base: false},
      kind: :save_work,
      manifest: %{},
      steps: [],
      limits: Keyword.fetch!(opts, :limits),
      image: Keyword.fetch!(opts, :image),
      runner_tree: Keyword.fetch!(opts, :runner_tree),
      claude_code_version: Keyword.fetch!(opts, :claude_code_version),
      session: %{resume_id: last_session(issue_id)},
      host_id: host_id,
      api_url: api_url
    }
  end

  # The session of the ticket's last run: its last `run.dispatched`.
  defp last_session(issue_id) do
    case TicketEvents.query(issue_id, types: ["run.dispatched"], limit: :all) do
      [_ | _] = dispatched -> session_of(issue_id, List.last(dispatched).payload)
      _none -> nil
    end
  end

  @doc """
  The git identity Symphony's clone at `directory` commits with, as a run on this Mac does: its
  `user.name` and `user.email` as git reads them there (the clone's config, else the user's, else
  the system's), each `Symphony AI <symphony-ai@users.noreply.github.com>`'s when git has none.
  `env` is added to git's environment (for tests).
  """
  @spec commit_identity(Path.t(), [{String.t(), String.t()}]) :: commit_identity()
  def commit_identity(directory, env \\ []) do
    %{
      name: git_config(directory, "user.name", env) || @default_commit_identity.name,
      email: git_config(directory, "user.email", env) || @default_commit_identity.email
    }
  end

  @doc "The identity a run's commits are made with when Symphony's clone has none."
  @spec default_commit_identity() :: commit_identity()
  def default_commit_identity, do: @default_commit_identity

  defp git_config(directory, key, env) do
    options = [stderr_to_stdout: true, env: env]

    case System.cmd("git", ["-C", directory | GitConfigCommands.subcommand_args(["config", "--get", key])], options) do
      {value, 0} -> if String.trim(value) == "", do: nil, else: String.trim(value)
      _unset -> nil
    end
  end

  @doc """
  Where a run of the ticket `ticket` (`repo_key`, `issue_id`) walking `steps` goes on: when the
  ticket's newest step event is a step paused on a question that is answered now
  (`SymphonyElixir.PhaseSteps.resume_point/2`), that step, the answers of every question the run
  asked at it, the ones still open and the session of the run that asked them (`t:resume/0`); else
  nil. An answer to one still open goes to the new run
  (`SymphonyElixir.RemoteRuns.RunQuestions.send_answer/1`). The runner cannot read the question, so Symphony reads it
  at dispatch: the run that asked it is gone (its runner was lost, or its host restarted), and the
  new run enters at the step with the answer instead of asking again. A pull request's run resumes
  nothing.
  """
  @spec resume(subject(), %{repo_key: String.t(), issue_id: String.t()}, [Step.t()]) :: resume() | nil
  def resume({:ticket, _issue_id}, %{repo_key: repo_key, issue_id: issue_id}, steps) do
    case PhaseSteps.resume_point(steps, %{repo_key: repo_key, issue_id: issue_id, sink: LocalSink}) do
      {step, questions} ->
        answered = Enum.filter(questions, &(&1.state == :answered))

        %{
          entry_step: step.id,
          answer: Control.answer_of(List.last(answered)),
          answers: Enum.map(answered, &Control.answer_of/1),
          awaiting: for(%{state: :open, id: id} <- questions, do: id),
          session_id: session_of(issue_id, hd(questions).asked_by)
        }

      nil ->
        nil
    end
  end

  def resume({:pull_request, _pull_request}, _ticket, _steps), do: nil

  # The newest agent session the run that asked the question reported (`agent.event` of kind
  # `session`, `SymphonyElixir.Runner.Walk`).
  defp session_of(issue_id, %{run_id: run_id}) when is_binary(run_id) do
    events = with {:error, _reason} <- TicketEvents.query(issue_id, types: ["agent.event"], run_id: run_id, limit: :all), do: []

    events
    |> Enum.filter(&(&1.payload[:kind] == "session"))
    |> Enum.map(&get_in(&1.payload, [:data, "session_id"]))
    |> Enum.filter(&is_binary/1)
    |> List.last()
  end

  defp session_of(_issue_id, _asker), do: nil

  # The changed answers a ticket's run takes at its first turn (`Control.corrections/2`); a pull
  # request's run has no ticket questions.
  # The ones its resume already gives as answers are not corrections: the run goes on from them as they are.
  defp corrections({:ticket, _issue_id}, ticket, kind, resume) do
    resumed = for %{question_id: id} <- List.wrap(resume && resume.answers), do: id
    ticket |> Control.corrections(Atom.to_string(kind)) |> Enum.reject(&(&1.question_id in resumed))
  end

  defp corrections({:pull_request, _pull_request}, _ticket, _kind, _resume), do: []

  # A pull request's run has no ticket, and so no files.
  defp ticket_files({:ticket, issue_id}), do: issue_id |> TicketFiles.for_run() |> TicketFiles.to_spec()
  defp ticket_files({:pull_request, _pull_request}), do: []

  # The services attached to the ticket's runs (`SymphonyElixir.TicketServices`); a pull request's run has none.
  defp services({:ticket, issue_id}, manifest), do: TicketServices.for_run(issue_id, manifest)
  defp services({:pull_request, _pull_request}, _manifest), do: []

  defp steps(:qa, _manifest, opts) do
    case opts |> Keyword.get(:qa_steps, []) |> Enum.reject(&(&1.mode == "machine")) do
      [] -> [@qa_pass_step]
      agent_steps -> Enum.map(agent_steps, &qa_step(&1, Enum.map(agent_steps, fn agent_step -> agent_step.id end)))
    end
  end

  defp steps(kind, manifest, _opts), do: StepList.steps(kind, manifest)

  # An agent step of `phases.qa`, as the central list's steps are carried. Its `on_fail` stays only
  # when it names another agent step of the pass.
  defp qa_step(%Phases.Step{} = step, agent_step_ids) do
    fields = step |> Map.from_struct() |> Map.take([:id, :title, :mode, :prompt, :answer, :timeout_ms, :no_result_limit, :model, :effort, :session, :repeat])
    on_fail = if step.on_fail in agent_step_ids, do: step.on_fail
    struct(Step, fields |> Map.put(:on_fail, on_fail) |> Map.reject(fn {_key, value} -> is_nil(value) end))
  end

  # A UI adapter the run drives an app with: the tree of its folder in this build and the artifact
  # the host fetches it from (`BuildInfo.adapter_tree/1`).
  defp adapter(name), do: %{name: name, tree: BuildInfo.adapter_tree(name), artifact: BuildInfo.adapter_artifact(name)}

  # The UI adapter whose browser the run's commands use (`SymphonyElixir.Runner.PlaywrightBrowser`): the host
  # fetches it before it makes the sandbox, and it opens no tool.
  defp browser_adapter(nil), do: nil
  defp browser_adapter(name), do: adapter(name)

  defp context({:pull_request, _pull_request}, _ticket, _kind, _opts), do: TicketContext.empty()
  defp context({:ticket, _issue_id}, ticket, kind, opts), do: TicketContext.gather(ticket, kind, run_id: Keyword.fetch!(opts, :run_id), phase: Keyword.get(opts, :phase))

  @doc """
  The subject of a spec as kept (`encode/1`): `{:ticket, issue_id}` or `{:pull_request, ...}`. A spec
  kept before runs had a subject names its ticket only, and is that ticket's.
  """
  @spec subject(map()) :: subject()
  def subject(%{subject: %{type: "pull_request", repository: repository, number: number} = pull_request}),
    do: {:pull_request, %{repository: repository, number: number, head_sha: Map.get(pull_request, :head_sha)}}

  def subject(%{ticket: %{issue_id: issue_id}}), do: {:ticket, issue_id}

  @doc """
  The spec Symphony kept for run `run_id` when it dispatched it (`SymphonyElixir.RunStore.get_run_spec/1`),
  the map `encode/1` returns, when it names the run's ticket; `:unknown_run` for a run with none
  and for a store that cannot read it.
  """
  @spec stored(String.t()) :: {:ok, map()} | {:error, :unknown_run}
  def stored(run_id) when is_binary(run_id) do
    case RunStore.get_run_spec(run_id) do
      %{ticket: %{repo_key: repo_key, issue_id: issue_id}} = spec when is_binary(repo_key) and is_binary(issue_id) ->
        {:ok, spec}

      _none_or_unreadable ->
        {:error, :unknown_run}
    end
  end

  @doc "The spec as a JSON-safe map: what the runner receives."
  @spec encode(t()) :: map()
  def encode(%__MODULE__{} = spec) do
    spec
    |> Map.from_struct()
    |> Map.update!(:kind, &Atom.to_string/1)
    |> Map.update!(:subject, &encode_subject/1)
    |> Map.update!(:context, &TicketContext.encode/1)
  end

  defp encode_subject({:ticket, issue_id}), do: %{type: "ticket", issue_id: issue_id}
  defp encode_subject({:pull_request, pull_request}), do: Map.put(pull_request, :type, "pull_request")

  defp encode_step(%Step{} = step) do
    step
    |> Map.from_struct()
    |> Map.new(fn
      {key, value} when is_atom(value) and not is_nil(value) and not is_boolean(value) -> {key, Atom.to_string(value)}
      pair -> pair
    end)
  end
end
