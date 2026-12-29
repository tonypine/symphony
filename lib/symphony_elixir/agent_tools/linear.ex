defmodule SymphonyElixir.AgentTools.Linear do
  @moduledoc """
  Narrow Linear operations exposed to agent prompts.

  The current issue id is supplied by Symphony session context. Callers cannot
  pass an issue id through tool arguments.
  """

  require Logger

  alias SymphonyElixir.AgentSandboxConfig
  alias SymphonyElixir.AgentTools.Linear.CommentRegistry
  alias SymphonyElixir.AgentTools.SecretScanner
  alias SymphonyElixir.AgentTools.TicketLedger
  alias SymphonyElixir.AgentTools.TicketRepo
  alias SymphonyElixir.CheckProof
  alias SymphonyElixir.CiFix
  alias SymphonyElixir.Config
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Config.Schema.Workspace.Attachments
  alias SymphonyElixir.DecisionMove
  alias SymphonyElixir.DecisionRequest
  alias SymphonyElixir.Decisions
  alias SymphonyElixir.DescriptionLock
  alias SymphonyElixir.Dispatch.DependsOn
  alias SymphonyElixir.HumanActions
  alias SymphonyElixir.HumanActions.Request
  alias SymphonyElixir.IssueSummary
  alias SymphonyElixir.Linear.{Client, Issue, TransientRetry}
  alias SymphonyElixir.LinearCopy
  alias SymphonyElixir.PathSafety
  alias SymphonyElixir.PathUnlock
  alias SymphonyElixir.Pauses.Projector
  alias SymphonyElixir.PhaseSteps
  alias SymphonyElixir.PromptSafety
  alias SymphonyElixir.Questions
  alias SymphonyElixir.RemoteRuns.SandboxRemoval
  alias SymphonyElixir.RunStore
  alias SymphonyElixir.SensitivePath
  alias SymphonyElixir.TicketCreation
  alias SymphonyElixir.TicketDescription
  alias SymphonyElixir.TicketEvents
  alias SymphonyElixir.TicketJourney
  alias SymphonyElixir.TicketRecord
  alias SymphonyElixir.TicketSignals
  alias SymphonyElixir.TicketState
  alias SymphonyElixir.TransitionGuard
  alias SymphonyElixir.Walkthrough

  # Who asks and withdraws an agent's requests (`SymphonyElixir.Questions`).
  @asking_run %{kind: :run, name: "The run"}
  @comment_limit_default 50
  @comment_limit_max 100
  @title_max_length 120
  @public_file_upload_max_bytes 5 * 1024 * 1024
  @private_file_upload_max_bytes 50 * 1024 * 1024
  @default_attachment_allowed_hosts ["github.com"]
  # Moving an issue to `Merging` is how a human approves a merge, so agents may not do it.
  # Every sub-issue Symphony files lands in Todo; a sibling it waits on holds it through its stored
  # dependency.
  @todo_state "Todo"
  # Where a withdrawn request's issue goes back to when its history doesn't say.
  # A project update notifies everyone following the project, so a run may post only one.
  @project_update_cap_per_run 1
  @project_update_healths ["onTrack", "atRisk", "offTrack"]
  # Requests for a human are deduplicated by title, so this only bounds a run that loops.
  @human_action_cap_per_run 5
  @human_action_max_tradeoffs 3
  # Documents hold a ticket's long-lived artifacts, edited over several runs; this bounds a run that loops.
  @document_cap_per_run 10
  @document_attachment_first 100
  # An issue attachment whose metadata carries this key marks a document Symphony created for the
  # issue, so a later run on it may edit the document. A person cannot set attachment metadata.
  @document_metadata_key "symphonyDocumentId"
  @document_title_separator " · "

  @uuid_pattern ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i

  @current_issue_query """
  query SymphonyAgentCurrentIssue($id: String!) {
    issue(id: $id) {
      id
      identifier
      priority
      state { id name type }
      team { id key name }
      project { id name }
      branchName
      url
      assignee { id name }
      createdAt
      updatedAt
    }
  }
  """

  @comments_query """
  query SymphonyAgentIssueComments($id: String!, $limit: Int!) {
    issue(id: $id) {
      comments(last: $limit, orderBy: createdAt) {
        nodes {
          id
          body
          createdAt
          updatedAt
          user { id name }
          parent { id }
        }
      }
    }
  }
  """

  @team_states_query """
  query SymphonyAgentIssueTeamStates($id: String!) {
    issue(id: $id) {
      labels {
        nodes {
          name
        }
      }
      attachments(first: 50) {
        nodes {
          url
        }
      }
      state {
        name
        type
      }
      team {
        states {
          nodes {
            id
            name
            type
          }
        }
      }
    }
  }
  """

  @viewer_query """
  query SymphonyAgentViewer {
    viewer {
      id
    }
  }
  """

  @update_issue_state_mutation """
  mutation SymphonyAgentUpdateIssueState($id: String!, $stateId: String!) {
    issueUpdate(id: $id, input: { stateId: $stateId }) {
      success
      issue {
        id
        identifier
        state { id name type }
      }
    }
  }
  """

  @add_comment_mutation """
  mutation SymphonyAgentAddComment($issueId: String!, $body: String!) {
    commentCreate(input: { issueId: $issueId, body: $body }) {
      success
      comment {
        id
        body
        url
      }
    }
  }
  """

  # The review brief's comment, under an id Symphony chose and stored first.
  @create_review_brief_mutation """
  mutation SymphonyAgentCreateReviewBrief($id: String!, $issueId: String!, $body: String!) {
    commentCreate(input: { id: $id, issueId: $issueId, body: $body }) {
      success
      comment {
        id
        url
      }
    }
  }
  """

  @existing_comment_query """
  query SymphonyAgentExistingComment($ids: [ID!]!) {
    comments(filter: { id: { in: $ids } }, first: 1) {
      nodes { id }
    }
  }
  """

  @add_reply_mutation """
  mutation SymphonyAgentAddReply($issueId: String!, $parentId: String!, $body: String!) {
    commentCreate(input: { issueId: $issueId, parentId: $parentId, body: $body }) {
      success
      comment {
        id
        body
        url
      }
    }
  }
  """

  @update_comment_mutation """
  mutation SymphonyAgentUpdateComment($id: String!, $body: String!) {
    commentUpdate(id: $id, input: { body: $body }) {
      success
      comment {
        id
        body
        url
      }
    }
  }
  """

  @delete_comment_mutation """
  mutation SymphonyAgentDeleteComment($id: String!) {
    commentDelete(id: $id) {
      success
    }
  }
  """

  @attach_url_mutation """
  mutation SymphonyAgentAttachURL($issueId: String!, $url: String!, $title: String) {
    attachmentLinkURL(issueId: $issueId, url: $url, title: $title) {
      success
      attachment {
        id
        title
        url
      }
    }
  }
  """

  @file_upload_mutation """
  mutation SymphonyAgentFileUpload($filename: String!, $contentType: String!, $size: Int!, $makePublic: Boolean) {
    fileUpload(filename: $filename, contentType: $contentType, size: $size, makePublic: $makePublic) {
      success
      uploadFile {
        uploadUrl
        assetUrl
        headers {
          key
          value
        }
      }
    }
  }
  """

  @attachment_create_mutation """
  mutation SymphonyAgentAttachFile($issueId: String!, $url: String!, $title: String!) {
    attachmentCreate(input: { issueId: $issueId, url: $url, title: $title }) {
      success
      attachment {
        id
        title
        url
      }
    }
  }
  """

  @project_update_scope_query """
  query SymphonyAgentProjectUpdateScope($id: String!) {
    issue(id: $id) {
      project { id }
    }
  }
  """

  @create_project_update_mutation """
  mutation SymphonyAgentCreateProjectUpdate($input: ProjectUpdateCreateInput!) {
    projectUpdateCreate(input: $input) {
      success
      projectUpdate {
        id
        url
        health
      }
    }
  }
  """

  @document_scope_query """
  query SymphonyAgentDocumentScope($id: String!, $first: Int!) {
    issue(id: $id) {
      id
      identifier
      project { id }
      attachments(first: $first) {
        nodes { metadata }
      }
    }
  }
  """

  # A QA pass reads the parent's documents too (its Screens document sits on the parent).
  @readable_document_scope_query """
  query SymphonyAgentReadableDocumentScope($id: String!, $first: Int!) {
    issue(id: $id) {
      id
      identifier
      attachments(first: $first) {
        nodes { metadata }
      }
      parent {
        identifier
        attachments(first: $first) {
          nodes { metadata }
        }
      }
    }
  }
  """

  @create_document_mutation """
  mutation SymphonyAgentCreateDocument($input: DocumentCreateInput!) {
    documentCreate(input: $input) {
      success
      document { id title url }
    }
  }
  """

  @update_document_mutation """
  mutation SymphonyAgentUpdateDocument($id: String!, $input: DocumentUpdateInput!) {
    documentUpdate(id: $id, input: $input) {
      success
      document { id title url }
    }
  }
  """

  @attach_document_mutation """
  mutation SymphonyAgentAttachDocument($input: AttachmentCreateInput!) {
    attachmentCreate(input: $input) {
      success
      attachment { id url }
    }
  }
  """

  @document_query """
  query SymphonyAgentDocument($id: String!) {
    document(id: $id) {
      id
      title
      content
      url
      updatedAt
    }
  }
  """

  @documents_query """
  query SymphonyAgentDocuments($ids: [ID!]!, $first: Int!) {
    documents(filter: { id: { in: $ids } }, first: $first) {
      nodes { id title url updatedAt }
    }
  }
  """

  @update_issue_description_mutation """
  mutation SymphonyAgentUpdateIssueDescription($id: String!, $description: String!) {
    issueUpdate(id: $id, input: { description: $description }) {
      success
      issue { id url }
    }
  }
  """

  @type context :: %{
          optional(:issue) => Issue.t() | map(),
          optional(:issue_id) => String.t(),
          optional(:workspace) => Path.t(),
          optional(:comment_registry) => CommentRegistry.t() | nil,
          optional(:command_security) => map(),
          optional(atom()) => term()
        }

  @spec get_current_issue(context(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_current_issue(context, opts \\ []) do
    with {:ok, issue_id} <- current_issue_id(context),
         {:ok, linear_id} <- linear_issue(issue_id),
         {:ok, body} <- signed_graphql(@current_issue_query, %{id: linear_id}, opts) do
      with {:ok, issue} <- fetch_path(body, ["data", "issue"], :issue_not_found) do
        {:ok, issue |> without_ticket_text() |> wrap_issue()}
      end
    end
  end

  # Symphony's own read of the ticket's comments, to find the ones it wrote (its comment registry, the
  # QA report). No agent tool returns it.
  @spec get_comments(context(), integer() | nil, keyword()) :: {:ok, [map()]} | {:error, term()}
  def get_comments(context, limit \\ @comment_limit_default, opts \\ []) do
    with {:ok, issue_id} <- current_issue_id(context),
         {:ok, normalized_limit} <- normalize_limit(limit),
         {:ok, linear_id} <- linear_issue(issue_id),
         {:ok, body} <- signed_graphql(@comments_query, %{id: linear_id, limit: normalized_limit}, opts),
         {:ok, nodes} <- fetch_path(body, ["data", "issue", "comments", "nodes"], []) do
      {:ok, nodes |> Enum.reverse() |> Enum.map(&wrap_comment(&1, context, "linear_get_comments", opts))}
    end
  end

  @spec update_state(context(), String.t()) :: {:ok, map()} | {:error, term()}
  def update_state(context, state_name_or_id), do: update_state(context, state_name_or_id, [])

  @spec update_state(context(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def update_state(context, state_name_or_id, opts) when is_binary(state_name_or_id) do
    # The repository of the ticket's record is resolved before anything is read from or written to
    # Linear: a ticket whose record names no configured repository is the tool's error, logged
    # (`SymphonyElixir.AgentTools.TicketRepo`).
    with {:ok, issue_id} <- current_issue_id(context),
         {:ok, repo_key} <- TicketRepo.resolve(context),
         result <- resolve_state_id(context, repo_key, issue_id, state_name_or_id, opts) do
      case result do
        {:ok, {:state, state_id}, move} -> apply_state(repo_key, issue_id, state_id, move, opts)
        {:hold, kind, attrs} -> apply_hold(context, issue_id, kind, attrs, opts)
        {:error, _reason} = error -> error
      end
    end
  end

  def update_state(_context, _state_name_or_id, _opts), do: {:error, :invalid_state}

  # The record is written first, as `TransitionGuard.perform/4` does: the agent's move is Symphony's
  # own, so the ticket's record takes the target as its phase (`TicketSignals.record_phase/3`) before
  # Linear is asked, and a later read of Linear finds no drift to move back
  # (`SymphonyElixir.TicketObservation`). A move Linear doesn't make puts the record's phase back: the
  # agent gets the error and the ticket stays where it was. Until Linear answered, the record is marked
  # not settled in the phase written ahead (`TicketSignals.record_phase_ahead/3`), so nothing reads the
  # ticket as ended for good; the write that confirms the move or puts the phase back drops the mark.
  # A move it made into a terminal state ended the ticket, and only then do its sandboxes on hosts and
  # its saved work go (`SymphonyElixir.RemoteRuns.SandboxRemoval`).
  defp apply_state(repo_key, issue_id, state_id, move, opts) do
    before = TicketSignals.recorded_phase(repo_key, issue_id)
    :ok = TicketSignals.record_phase_ahead(repo_key, issue_id, move.to)

    with {:ok, linear_id} <- linear_issue(issue_id),
         {:ok, response} <- graphql(@update_issue_state_mutation, %{id: linear_id, stateId: state_id}, opts),
         {:ok, result} <- check_mutation_success(response, "issueUpdate") do
      :ok = TicketSignals.settle_phase(repo_key, issue_id)
      :ok = SandboxRemoval.after_phase_entered(repo_key, issue_id, move.to)
      record_fix_verdict(repo_key, issue_id, move)
      {:ok, result}
    else
      error ->
        :ok = TicketSignals.restore_phase(repo_key, issue_id, before)
        error
    end
  end

  # A CI Fix ticket the fixing agent sends to Rework is the lane's substantive verdict: the repair
  # needs a real change, so the ticket re-enters review instead of returning to its origin
  # (`SymphonyElixir.CiFix`). The move itself is this tool's ordinary validated state request; only
  # the verdict is recorded, and best-effort, like every other ledger write.
  defp record_fix_verdict(repo_key, issue_id, %{fix_verdict: verdict} = move) when is_binary(verdict) do
    CiFix.record_verdict(repo_key, issue_id, verdict, %{to: move.to})
  end

  defp record_fix_verdict(_repo_key, _issue_id, _move), do: :ok

  # The Backlog escape hatch is retired: the guard paused the ticket instead of moving it
  # (`SymphonyElixir.TransitionGuard`), so it keeps its phase and gains the `Blocked` label with the
  # reason recorded. A run that marked the issue blocked by open tickets waits on them, and the pause
  # lifts on its own once they are terminal; otherwise a person lifts it with `Unblock`. The agent did
  # not move the issue.
  defp apply_hold(_context, _issue_id, :blocked, attrs, _opts) do
    {:ok,
     %{
       "held" => true,
       "hold" => "Blocked",
       "reason" => Map.get(attrs, :reason),
       "clearing_condition" => Map.get(attrs, :clearing_condition),
       "message" =>
         "The issue stays in its current state with the `Blocked` label. " <>
           "Symphony lifts the pause when what it waits on clears, and a person lifts it " <>
           "with Unblock; do not move the issue yourself."
     }}
  end

  @spec add_comment(context(), String.t()) :: {:ok, map()} | {:error, term()}
  def add_comment(context, body), do: add_comment(context, body, [])

  @spec add_comment(context(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def add_comment(context, body, opts) when is_binary(body) do
    with {:ok, issue_id} <- current_issue_id(context),
         :ok <- reject_ruling(body),
         {:ok, mutation, variables} <- comment_create(issue_id, body, Keyword.get(opts, :parent_id)),
         :ok <- reject_unlock_answer(issue_id, variables),
         :ok <- SecretScanner.reject_fields_if_secret_pattern([body: body], context, "linear_add_comment", opts),
         {:ok, linear_id} <- linear_issue(issue_id),
         {:ok, response} <- graphql(mutation, %{variables | issueId: linear_id}, opts),
         {:ok, response} <- check_mutation_success(response, "commentCreate") do
      comment_id = get_in(response, ["data", "commentCreate", "comment", "id"])
      CommentRegistry.record(Map.get(context, :comment_registry), comment_id)
      {:ok, response}
    end
  end

  def add_comment(_context, _body, _opts), do: {:error, :invalid_comment_body}

  # With `parent_id` the comment is a reply under that comment on the current issue.
  defp comment_create(issue_id, body, nil), do: {:ok, @add_comment_mutation, %{issueId: issue_id, body: body}}

  defp comment_create(issue_id, body, parent_id) when is_binary(parent_id) do
    if String.trim(parent_id) == "",
      do: {:error, :invalid_comment_parent},
      else: {:ok, @add_reply_mutation, %{issueId: issue_id, parentId: String.trim(parent_id), body: body}}
  end

  defp comment_create(_issue_id, _body, _parent_id), do: {:error, :invalid_comment_parent}

  # A reply under a decision request is the person's answer, and the agent posts as that person: a
  # reply under a request whose options unlock protected paths would grant them (`PathUnlock`). The
  # request comments are the ticket record's: each question's request comment, as the pause
  # projector kept it from Linear's answer to the write.
  defp reject_unlock_answer(issue_id, %{parentId: parent_id}) do
    if parent_id in unlocking_request_comments(issue_id), do: {:error, :path_unlock_answer}, else: :ok
  end

  defp reject_unlock_answer(_issue_id, _variables), do: :ok

  defp unlocking_request_comments(issue_id) do
    case RunStore.get_ticket_state(issue_id) do
      %{} = record ->
        %{questions: questions, projected: projected} = TicketState.normalize(record)
        comments = get_in(projected || %{}, [:comments]) || %{}

        for %{id: id, options: options} <- questions,
            Enum.any?(options, &(&1.unlocks != [])),
            %{comment: comment} <- [comments[id]],
            is_binary(comment),
            do: comment

      _none ->
        []
    end
  end

  @spec update_comment(context(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def update_comment(context, comment_id, body), do: update_comment(context, comment_id, body, [])

  @spec update_comment(context(), String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def update_comment(context, comment_id, body, opts) when is_binary(comment_id) and is_binary(body) do
    with :ok <- verify_comment_owner(context, comment_id),
         :ok <- reject_truncated_body(body),
         :ok <- reject_ruling(body),
         :ok <- SecretScanner.reject_fields_if_secret_pattern([body: body], context, "linear_update_comment", opts),
         {:ok, response} <- graphql(@update_comment_mutation, %{id: comment_id, body: body}, opts) do
      check_mutation_success(response, "commentUpdate")
    end
  end

  def update_comment(_context, _comment_id, _body, _opts), do: {:error, :invalid_comment}

  @doc """
  Writes the ticket's one review brief: the first call creates its comment on the current issue, and
  every later one, from any run of the ticket, edits that comment in place. The ticket's record says
  which comment it is (`review_brief`, `SymphonyElixir.TicketState`): Symphony chooses the comment's
  id and stores it before Linear is asked, so a call that failed at any point is safe to make again
  and never posts a second brief. A stored comment Linear no longer has is replaced by a new one.

  The link in the summary block of the issue's description is pointed at the comment when the
  description has the block; `update_issue_summary/3` writes the same link with the block. The
  description's lock (`SymphonyElixir.DescriptionLock`) is held throughout, so two calls at once
  write one brief. The answer is the comment's `url` and whether it was `created` or `edited`.

  A brief Linear could not be given (Linear out of reach, or the ticket's Linear issue not created
  yet) is `kept`: the record holds its text (`pending_body`) with a `:review_brief` mark, and the
  reconciler writes it (`write_pending_review_brief/2`).
  """
  @spec write_review_brief(context(), String.t() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def write_review_brief(context, body, opts \\ []) do
    with {:ok, issue_id} <- current_issue_id(context),
         :ok <- require_review_brief_body(body),
         :ok <- reject_truncated_body(body),
         :ok <- reject_ruling(body),
         :ok <- SecretScanner.reject_fields_if_secret_pattern([body: body], context, "linear_write_review_brief", opts) do
      DescriptionLock.locked(issue_id, fn -> write_or_keep_review_brief(issue_id, body, opts) end)
    end
  end

  @doc """
  Writes the review brief the record of `issue_id` keeps for Linear (`pending_body`), as
  `write_review_brief/3` does. `:ok` once Linear has it, or when none is kept.
  """
  @spec write_pending_review_brief(String.t(), keyword()) :: :ok | {:error, term()}
  def write_pending_review_brief(issue_id, opts \\ []) when is_binary(issue_id) do
    DescriptionLock.locked(issue_id, fn -> issue_id |> RunStore.get_ticket_state() |> write_pending_brief(opts) end)
  end

  defp write_pending_brief(%{issue_id: issue_id, review_brief: %{pending_body: body}}, opts) do
    with {:ok, _written} <- write_review_brief_comment(issue_id, body, opts), do: :ok
  end

  defp write_pending_brief({:error, _reason} = error, _opts), do: error
  defp write_pending_brief(_none_kept, _opts), do: :ok

  defp write_or_keep_review_brief(issue_id, body, opts) do
    with {:error, reason} = error <- write_review_brief_comment(issue_id, body, opts) do
      if keep_for_linear?(issue_id, reason), do: keep_review_brief(issue_id, body, reason, opts), else: error
    end
  end

  defp keep_review_brief(issue_id, body, reason, opts) do
    store = Keyword.get(opts, :store, RunStore)
    record = issue_id |> store.get_ticket_state() |> TicketState.normalize()
    brief = record.review_brief || %{comment_id: LinearCopy.new_linear_id(), url: nil}

    with :ok <- store.update_ticket_state(issue_id, %{review_brief: Map.put(brief, :pending_body, body)}),
         do: {:ok, kept_for_linear(issue_id, :review_brief, reason)}
  end

  # Whether Linear could not be given a write for a reason that passes: it can't be reached, or the
  # ticket's Linear issue is not created yet. Anything Linear refused is the agent's to read.
  defp keep_for_linear?(issue_id, :no_linear_reference) do
    case RunStore.get_ticket_state(issue_id) do
      %{} = record -> TicketState.linear_behind?(record)
      _none -> false
    end
  end

  defp keep_for_linear?(_issue_id, reason), do: TransientRetry.transient?(reason)

  # The record holds the text: its mark has the reconciler write it once Linear can be given it.
  defp kept_for_linear(issue_id, projection, reason) do
    %{repo_key: repo_key} = RunStore.get_ticket_state(issue_id)
    TicketSignals.mark_projection(repo_key, issue_id, projection, reason)

    %{
      "result" => "kept",
      "message" =>
        "Linear could not be reached. Symphony keeps this text and writes it to Linear itself once Linear answers, " <>
          "so don't write it again."
    }
  end

  defp require_review_brief_body(body) do
    if is_binary(body) and String.trim(body) != "", do: :ok, else: {:error, :invalid_review_brief_body}
  end

  defp write_review_brief_comment(issue_id, body, opts) do
    store = Keyword.get(opts, :store, RunStore)
    record = store.get_ticket_state(issue_id)
    keep = &store.update_ticket_state(issue_id, %{review_brief: &1})

    with {:ok, description} <- TicketDescription.base(record),
         {:ok, linear_id} <- linear_issue(issue_id),
         stored = TicketState.normalize(record).review_brief,
         # The text kept for Linear stays on the record until Linear has it.
         keep_new = &keep.(Map.merge(&1, Map.take(stored || %{}, [:pending_body]))),
         create = fn -> create_review_brief(linear_id, body, keep_new, opts) end,
         {:ok, result, %{url: url} = brief} <- edit_or_create_review_brief(stored, body, create, opts),
         :ok <- keep.(brief),
         :ok <- link_review_brief(issue_id, description, url, store, opts) do
      {:ok, %{"url" => url, "result" => result}}
    end
  end

  defp edit_or_create_review_brief(nil, _body, create, _opts), do: create.()

  defp edit_or_create_review_brief(%{comment_id: comment_id}, body, create, opts) do
    with {:error, reason} = error <- edit_review_brief(comment_id, body, opts) do
      if not TransientRetry.transient?(reason) and comment_gone?(comment_id, opts), do: create.(), else: error
    end
  end

  # The id is kept before Linear is asked, so a create whose answer is lost is found by the next call.
  defp create_review_brief(linear_id, body, keep, opts) do
    comment_id = LinearCopy.new_linear_id()
    variables = %{id: comment_id, issueId: linear_id, body: body}

    with :ok <- keep.(%{comment_id: comment_id, url: nil}),
         {:ok, response} <- graphql(@create_review_brief_mutation, variables, opts) do
      written_review_brief(response, "commentCreate", "created", comment_id)
    end
  end

  defp edit_review_brief(comment_id, body, opts) do
    with {:ok, response} <- graphql(@update_comment_mutation, %{id: comment_id, body: body}, opts) do
      written_review_brief(response, "commentUpdate", "edited", comment_id)
    end
  end

  defp written_review_brief(response, field, result, comment_id) do
    with {:ok, response} <- check_mutation_success(response, field) do
      case get_in(response, ["data", field, "comment", "url"]) do
        url when is_binary(url) -> {:ok, result, %{comment_id: comment_id, url: url}}
        _none -> {:error, :review_brief_not_returned}
      end
    end
  end

  # Asked only after an edit failed. An answer that can't be read is no proof the comment is gone.
  defp comment_gone?(comment_id, opts) do
    case graphql(@existing_comment_query, %{ids: [comment_id]}, opts) do
      {:ok, body} -> get_in(body, ["data", "comments", "nodes"]) == []
      {:error, _reason} -> false
    end
  end

  defp link_review_brief(issue_id, description, url, store, opts) do
    case IssueSummary.put_review_brief(description, url) do
      ^description ->
        :ok

      linked ->
        case write_or_keep_description(issue_id, linked, store, opts) do
          {:ok, _written_or_kept} -> :ok
          {:error, reason} -> {:error, {:review_brief_link_failed, url, reason}}
        end
    end
  end

  @spec delete_comment(context(), String.t()) :: {:ok, map()} | {:error, term()}
  def delete_comment(context, comment_id), do: delete_comment(context, comment_id, [])

  @spec delete_comment(context(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def delete_comment(context, comment_id, opts) when is_binary(comment_id) do
    with :ok <- verify_comment_owner(context, comment_id),
         {:ok, response} <- graphql(@delete_comment_mutation, %{id: comment_id}, opts),
         {:ok, response} <- check_mutation_success(response, "commentDelete") do
      CommentRegistry.remove(Map.get(context, :comment_registry), comment_id)
      {:ok, response}
    end
  end

  def delete_comment(_context, _comment_id, _opts), do: {:error, :invalid_comment}

  @spec list_own_comment_ids(context(), keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def list_own_comment_ids(context, opts \\ []) do
    with {:ok, _issue_id} <- current_issue_id(context),
         {:ok, viewer_id} <- viewer_id(opts),
         {:ok, comments} <- get_comments(context, @comment_limit_max, opts) do
      ids =
        comments
        |> Enum.filter(fn comment -> get_in(comment, ["user", "id"]) == viewer_id end)
        |> Enum.map(& &1["id"])
        |> Enum.filter(&is_binary/1)

      {:ok, ids}
    end
  end

  @spec recover_comment_registry_seeds(map(), String.t() | atom() | nil) :: [String.t()]
  def recover_comment_registry_seeds(issue, tracker_kind),
    do: recover_comment_registry_seeds(issue, tracker_kind, [])

  @spec recover_comment_registry_seeds(map(), String.t() | atom() | nil, keyword()) :: [String.t()]
  def recover_comment_registry_seeds(issue, "linear", opts) do
    label = "seeding the comment registry for issue_id=#{Map.get(issue, :id)} issue_identifier=#{Map.get(issue, :identifier)}"
    retry_opts = opts |> Keyword.get(:linear_retry_opts, []) |> Keyword.put(:label, label)

    case TransientRetry.run(fn -> list_own_comment_ids(%{issue: issue}, opts) end, retry_opts) do
      {:ok, ids} ->
        ids

      {:error, reason} ->
        Logger.warning("Failed to seed comment registry from Linear: #{inspect(reason)}")
        []
    end
  end

  def recover_comment_registry_seeds(_issue, _tracker_kind, _opts), do: []

  @spec attach_url(context(), String.t(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def attach_url(context, url, title), do: attach_url(context, url, title, [])

  @spec attach_url(context(), String.t(), String.t() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def attach_url(context, url, title, opts) when is_binary(url) do
    with {:ok, issue_id} <- current_issue_id(context),
         {:ok, normalized_url} <- validate_url(url, opts),
         {:ok, normalized_title} <- normalize_title(title),
         :ok <-
           SecretScanner.reject_fields_if_secret_pattern(
             [url: normalized_url, title: normalized_title],
             context,
             "linear_attach_url",
             opts
           ),
         {:ok, linear_id} <- linear_issue(issue_id),
         {:ok, response} <-
           graphql(@attach_url_mutation, %{issueId: linear_id, url: normalized_url, title: normalized_title}, opts) do
      check_mutation_success(response, "attachmentLinkURL")
    end
  end

  def attach_url(_context, _url, _title, _opts), do: {:error, :invalid_url}

  @spec attach_file(context(), Path.t(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def attach_file(context, local_path, title), do: attach_file(context, local_path, title, [])

  @doc """
  Uploads the workspace file at `local_path` to Linear and attaches it to the current issue. In a
  QA session (`opts[:qa_verdict_sink]`, the QA process), a successful upload also sends the sink
  `{:qa_upload, path, urls}`: the file's resolved path and its Linear URLs, the attachment's first,
  so the pass can point the evidence the agent cites at the file it keeps (`SymphonyElixir.QaAgent`).
  """
  @spec attach_file(context(), Path.t(), String.t() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def attach_file(context, local_path, title, opts) when is_binary(local_path) do
    with {:ok, issue_id} <- current_issue_id(context),
         {:ok, workspace} <- workspace(context),
         {:ok, path} <- validate_workspace_file(local_path, workspace),
         {:ok, normalized_title} <- normalize_title(title),
         {:ok, contents} <- file_read(path),
         :ok <-
           SecretScanner.reject_fields_if_secret_pattern(
             [title: normalized_title, file: contents],
             context,
             "linear_attach_file",
             opts
           ),
         {:ok, linear_id} <- linear_issue(issue_id),
         {:ok, upload} <- request_file_upload(path, opts),
         :ok <- put_upload(contents, upload, content_type(path), opts),
         {:ok, asset_url} <- upload_asset_url(upload),
         {:ok, response} <-
           graphql(
             @attachment_create_mutation,
             %{issueId: linear_id, url: asset_url, title: normalized_title || Path.basename(path)},
             opts
           ),
         {:ok, response} <- check_mutation_success(response, "attachmentCreate") do
      report_upload(Keyword.get(opts, :qa_verdict_sink), path, [get_in(response, ["data", "attachmentCreate", "attachment", "url"]), asset_url])
      {:ok, response}
    end
  end

  def attach_file(_context, _local_path, _title, _opts), do: {:error, :invalid_local_path}

  defp report_upload(sink, path, urls) when is_pid(sink) do
    send(sink, {:qa_upload, path, urls |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.uniq()})
  end

  defp report_upload(_sink, _path, _urls), do: :ok

  @doc """
  Creates a child of the current issue in Symphony's record (`SymphonyElixir.TicketCreation.file/2`),
  with a Symphony identifier, the current issue as its parent and its dependencies from the start,
  scoped from the current issue's record: its Linear issue is created from the record afterwards
  (`SymphonyElixir.LinearCopy`), in the same team and project, assigned to the same assignee, and no
  Linear call is made here. The answer, `%{"issue" => %{"id", "identifier", "url", "state",
  "blockedBy", "blocks"}}`, names the Symphony id and identifier and no URL while the copy is behind.
  Its description is recorded as its ask (`source: parent`). It lands in `Todo` whatever issue files
  it: no sub-issue starts in `Backlog`. The current issue
  then gets a stored dependency on it (`:done`, `SymphonyElixir.RunStore.add_dependency/3`), so the
  split-off work lands first and the current issue continues once it is done, with no person
  promoting or linking anything. A
  dependency the store refuses is reported as `{:split_link_failed, identifier, current, reason}`
  after the child exists, so the run can retry it with `add_blocked_by/3`.

  Only `title`, `description`, `priority`, and `blocked_by` come from the caller;
  everything that scopes the new issue is read from the current issue. Without a `priority`, the
  child inherits the current issue's, so `tickets.priorities` dispatches it like its parent. A
  title this run already filed under the current issue is refused with the earlier sub-issue's
  identifier, so a looping run can't file the same sub-issue again and again.

  `blocked_by` lists identifiers of sibling sub-issues (the current issue's sub-tickets as its record
  lists them, or sub-issues this run created) that block the new one. Unknown identifiers are refused
  before anything is created; the new ticket is created with a stored `:done` dependency on each. No
  Linear blocker link is written.
  """
  @spec create_subissue(context(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def create_subissue(context, attrs, opts \\ []) when is_map(attrs) do
    create_child(context, attrs, :by_current_issue, opts)
  end

  @doc """
  Creates a follow-up child of the current issue, scoped exactly like `create_subissue/3`'s child
  (same team, project, assignee and parent, the parent's priority unless `attrs` names one, in
  `Todo`) and with the same validation, secret scan and per-run title deduplication.

  This is the machine-side filing path, for a flow that files a child an agent must not: an epic
  review files each gap it found as a follow-up (`SymphonyElixir.EpicReview`). Unlike
  `create_subissue/3`'s child, it makes no issue depend on the new one, and its `ticket.filed` kind
  is `follow_up`. No tool is registered for this function.
  """
  @spec create_follow_up(context(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def create_follow_up(context, attrs, opts \\ []) when is_map(attrs) do
    create_child(context, attrs, :follow_up, opts)
  end

  defp create_child(context, attrs, placement, opts) do
    registry = Map.get(context, :comment_registry)

    with {:ok, issue_id} <- current_issue_id(context),
         {:ok, title, description, priority, blocked_by} <- validate_subissue_fields(attrs),
         :ok <- reject_unlock_grant(description),
         :ok <-
           SecretScanner.reject_fields_if_secret_pattern(
             [title: title, description: description],
             context,
             "linear_create_subissue",
             opts
           ),
         :ok <- CommentRegistry.check_subissue_title(registry, issue_id, title),
         {:ok, repo_key} <- TicketRepo.resolve(context) do
      issue_id
      |> create_child_issue(
        {title, description, priority, blocked_by},
        placement,
        {registry, repo_key},
        opts
      )
      |> record_filed({context, repo_key}, issue_id, title, placement)
    end
  end

  # The child filed is the ticket's `ticket.filed`: a run's split-off, or an epic review's follow-up.
  # Best-effort, as the ledger's other writes from a tool are.
  defp record_filed({:ok, response} = created, {context, repo_key}, issue_id, title, placement) do
    identifier = get_in(response, ["issue", "identifier"])
    kind = if placement == :by_current_issue, do: "split_off", else: "follow_up"
    _ = TicketEvents.record(repo_key, issue_id, "ticket.filed", %{identifier: identifier, kind: kind, title: String.slice(title, 0, 300)}, run_id: Map.get(context, :run_id))
    created
  end

  defp record_filed(error, _context, _issue_id, _title, _placement), do: error

  # Stores that the ticket `issue_id` depends on each of `blockers` (identifier and id) being done.
  defp depend_on(issue_id, blockers) do
    Enum.reduce_while(blockers, :ok, fn {blocker, blocker_id}, :ok ->
      case RunStore.add_dependency(issue_id, blocker_id, :done) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:add_blocked_by_failed, blocker, reason}}}
      end
    end)
  end

  @doc """
  Marks the current issue blocked by existing tickets: it gets a stored `:done` dependency on each
  identifier in `blocked_by` (`SymphonyElixir.RunStore.add_dependency/3`), so the `:depends_on`
  dispatch gate holds it until every one is done. No Linear blocker link is written. Every
  identifier is looked up among the tickets Symphony tracks before any dependency is stored; one it
  doesn't track, and the current issue itself, are refused.
  """
  @spec add_blocked_by(context(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def add_blocked_by(context, attrs, _opts \\ []) when is_map(attrs) do
    with {:ok, issue_id} <- current_issue_id(context),
         {:ok, identifiers} <- validate_add_blocked_by(Map.get(attrs, "blocked_by")),
         {:ok, blockers} <- resolve_tracked(identifiers),
         :ok <- reject_self_blocker(blockers, issue_id),
         :ok <- depend_on(issue_id, blockers) do
      {:ok, %{"blockedBy" => identifiers}}
    end
  end

  defp validate_add_blocked_by(blocked_by) do
    if blocked_by != [] and valid_blocked_by?(blocked_by),
      do: {:ok, normalize_identifiers(blocked_by)},
      else: {:error, :invalid_add_blocked_by}
  end

  # Each identifier with the issue id of the ticket Symphony tracks under it.
  defp resolve_tracked(identifiers) do
    ids =
      for %{issue_identifier: identifier, issue_id: id} when is_binary(identifier) <- List.wrap(with({:error, _reason} <- RunStore.list_all_ticket_states(), do: [])),
          into: %{},
          do: {String.upcase(identifier), id}

    case Enum.reject(identifiers, &Map.has_key?(ids, &1)) do
      [] -> {:ok, Enum.map(identifiers, &{&1, Map.fetch!(ids, &1)})}
      unknown -> {:error, {:blocked_by_not_found, unknown}}
    end
  end

  defp reject_self_blocker(blockers, issue_id) do
    case Enum.find(blockers, fn {_identifier, id} -> id == issue_id end) do
      nil -> :ok
      {identifier, _id} -> {:error, {:blocked_by_self, identifier}}
    end
  end

  @doc """
  Posts a project update to the current issue's project. Only `body` and an optional `health`
  (`onTrack`, `atRisk`, `offTrack`) come from the caller; the project is read from the current
  issue. At most #{@project_update_cap_per_run} per run.
  """
  @spec create_project_update(context(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def create_project_update(context, attrs, opts \\ []) when is_map(attrs) do
    registry = Map.get(context, :comment_registry)

    with {:ok, issue_id} <- current_issue_id(context),
         {:ok, body, health} <- validate_project_update_fields(attrs),
         :ok <- SecretScanner.reject_fields_if_secret_pattern([body: body], context, "linear_create_project_update", opts),
         :ok <- CommentRegistry.reserve_project_update(registry, @project_update_cap_per_run) do
      case post_project_update(issue_id, body, health, opts) do
        {:ok, response} ->
          {:ok, response}

        {:error, _reason} = error ->
          CommentRegistry.release_project_update(registry)
          error
      end
    end
  end

  @doc """
  Records that the current issue needs something only a human can do: posts an
  `## Decision needed:` comment (`SymphonyElixir.HumanActions.Request`), which Symphony lists in
  the project's human-action update, and leaves the issue in its phase, paused on the Question it
  asks (`SymphonyElixir.Questions`), whose `Needs Decision` label the pause projector writes. It
  never adds a label itself. The request stays open until a person answers it, or the agent
  withdraws it. A request with the same title as a Question still open on the ticket's record is
  not posted again. A request whose title or question a person already answered, as the decisions
  on the ticket's record say (`SymphonyElixir.Decisions.stored/2`), is not posted at all: the
  result carries the recorded answer, which the run applies. Nothing is read from Linear. Every field is
  refused when it holds a secret pattern, and when it holds code the Director does not read
  (`SymphonyElixir.HumanActions.PlainWords`): the error names each token and its field. At most
  #{@human_action_cap_per_run} per run. A request over
  the limit is not asked: it is recorded on the ticket as `question.not_asked`.
  """
  @spec request_human_action(context(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def request_human_action(context, attrs, opts \\ []) when is_map(attrs) do
    registry = Map.get(context, :comment_registry)

    with {:ok, issue_id} <- current_issue_id(context),
         {:ok, request} <- validate_human_action(attrs),
         :ok <- reject_human_action_secrets(request, context, opts),
         {:ok, repo_key} <- TicketRepo.resolve(context),
         {:ok, settings} <- human_actions_settings(repo_key, opts),
         :ok <- reserve_human_action(registry, {context, repo_key}, issue_id, request) do
      case post_human_action(issue_id, repo_key, request, settings, Keyword.put(opts, :run_id, Map.get(context, :run_id))) do
        {:ok, %{"requested" => true}} = result ->
          CommentRegistry.record_human_action_request(registry)
          Keyword.get(opts, :refresh_human_actions, &HumanActions.refresh/0).()
          result

        {:ok, %{"reason" => "already_open"}} = result ->
          CommentRegistry.release_human_action(registry)
          CommentRegistry.record_human_action_request(registry)
          result

        other ->
          CommentRegistry.release_human_action(registry)
          other
      end
    end
  end

  defp reserve_human_action(registry, {context, repo_key}, issue_id, request) do
    with {:error, {:human_action_cap_reached, cap}} = refused <-
           CommentRegistry.reserve_human_action(registry, @human_action_cap_per_run) do
      payload = %{title: request.title, question: request.question, cap: cap}
      _ = TicketEvents.record(repo_key, issue_id, "question.not_asked", payload, run_id: Map.get(context, :run_id))
      refused
    end
  end

  defp validate_human_action(attrs) do
    %{"title" => title, "why" => why, "decision" => decision, "unblocks" => unblocks, "if_unanswered" => if_unanswered} =
      Map.merge(%{"title" => nil, "why" => nil, "decision" => nil, "unblocks" => nil, "if_unanswered" => nil}, attrs)

    case Enum.find(human_action_checks(title, decision, unblocks, if_unanswered), fn {valid?, _message} -> not valid?.() end) do
      {_check, message} when is_function(message, 0) ->
        {:error, {:invalid_human_action, message.()}}

      {_check, message} ->
        {:error, {:invalid_human_action, message}}

      nil ->
        request = %{
          title: Request.one_line(title),
          why: if(is_binary(why), do: why, else: ""),
          question: decision["question"],
          options: Enum.map(decision["options"], &decision_option/1),
          recommendation_reason: present_text(decision["recommendation_reason"]),
          if_unanswered: present_text(if_unanswered),
          unblocks: present_text(unblocks)
        }

        case DecisionRequest.check(request) do
          :ok -> {:ok, PathUnlock.describe_unlocks(request)}
          {:error, message} -> {:error, {:invalid_human_action, message}}
        end
    end
  end

  # The shape of the tool's input, in order and lazy: a later check relies on the earlier ones
  # having passed. What a request must say is the writer's standard (`DecisionRequest.check/1`).
  defp human_action_checks(title, decision, unblocks, if_unanswered) do
    options = DecisionRequest.option_count()

    [
      {fn -> non_blank?(title) end, "`title` must be a non-blank string."},
      {fn -> is_map(decision) end,
       "`decision` is required: one `question` and #{options.first} to #{options.last} `options`. " <>
         "A person only makes decisions; a check an agent can't run belongs to CI or a QA playbook, " <>
         "and a manual check that could be a test becomes a test."},
      {fn -> optional_string?(decision["question"]) end, "`decision.question` must be a string."},
      {fn -> is_list(decision["options"]) and length(decision["options"]) in options end,
       "`decision.options` must list #{options.first} to #{options.last} options, each with a `label` and an `effect`; " <>
         "with no real choice to make, there is nothing to ask a person."},
      {fn -> Enum.all?(decision["options"], &valid_decision_option?/1) end, "Each of `decision.options` needs a non-blank `label` and `effect`."},
      {fn -> Enum.all?(decision["options"], &valid_tradeoffs?(&1["tradeoffs"])) end,
       "Each option's `tradeoffs` lists at most #{DecisionRequest.max_tradeoffs()}, each with a `kind` (#{Enum.join(Request.tradeoff_kinds(), ", ")}) and a non-blank `text`."},
      {fn -> Enum.all?(decision["options"], &valid_unlocks?(&1["unlocks"])) end, "Each option's `unlocks` must be a list of protected paths, as strings."},
      {fn -> unprotected_unlocks(decision["options"]) == [] end,
       fn ->
         "`unlocks` names paths that are not protected: #{Enum.join(unprotected_unlocks(decision["options"]), ", ")}. " <>
           "It may only name the protected paths: #{Enum.join(AgentSandboxConfig.workspace_protected_paths(), ", ")}, " <>
           "or one path inside #{Enum.join(AgentSandboxConfig.file_grant_folders(), ", ")}."
       end},
      {fn -> Enum.all?(decision["options"], &valid_unlocks?(&1["waives"])) end, "Each option's `waives` must be a list of check ids, as strings."},
      {fn -> optional_string?(decision["recommendation_reason"]) end, "`decision.recommendation_reason` must be a string."},
      {fn -> optional_string?(unblocks) end, "`unblocks` must be a string."},
      {fn -> optional_string?(if_unanswered) end, "`if_unanswered` must be a string."}
    ]
  end

  defp non_blank?(value), do: is_binary(value) and String.trim(value) != ""

  defp optional_string?(value), do: is_nil(value) or is_binary(value)

  defp present_text(value), do: if(non_blank?(value), do: value)

  defp valid_decision_option?(%{} = option), do: non_blank?(option["label"]) and non_blank?(option["effect"])
  defp valid_decision_option?(_option), do: false

  defp valid_tradeoffs?(nil), do: true

  defp valid_tradeoffs?(tradeoffs) when is_list(tradeoffs) and length(tradeoffs) <= @human_action_max_tradeoffs,
    do: Enum.all?(tradeoffs, &valid_tradeoff?/1)

  defp valid_tradeoffs?(_tradeoffs), do: false

  defp valid_tradeoff?(%{"kind" => kind, "text" => text}), do: kind in Request.tradeoff_kinds() and non_blank?(text)
  defp valid_tradeoff?(_tradeoff), do: false

  defp valid_unlocks?(nil), do: true
  defp valid_unlocks?(unlocks) when is_list(unlocks), do: Enum.all?(unlocks, &non_blank?/1)
  defp valid_unlocks?(_unlocks), do: false

  defp unprotected_unlocks(options), do: options |> Enum.flat_map(&List.wrap(&1["unlocks"])) |> PathUnlock.unprotected() |> Enum.uniq()

  defp decision_option(option) do
    %{
      label: option["label"],
      effect: option["effect"],
      recommended: option["recommended"] == true,
      tradeoffs: for(tradeoff <- List.wrap(option["tradeoffs"]), do: %{kind: tradeoff["kind"], text: tradeoff["text"]})
    }
    |> put_option_unlocks(PathUnlock.protected(option["unlocks"]))
    |> put_option_waives(List.wrap(option["waives"]))
    |> put_back_to_review(option["back_to_review"])
    |> put_pause(option["pause"])
  end

  defp put_pause(option, true), do: Map.put(option, :pause, true)
  defp put_pause(option, _none), do: option

  defp put_back_to_review(option, true), do: Map.put(option, :back_to_review, true)
  defp put_back_to_review(option, _none), do: option

  defp put_option_waives(option, []), do: option
  defp put_option_waives(option, ids), do: Map.put(option, :waives, ids)

  defp put_option_unlocks(option, []), do: option
  defp put_option_unlocks(option, unlocks), do: Map.put(option, :unlocks, unlocks)

  defp reject_human_action_secrets(request, context, opts) do
    options = Enum.map_join(request.options, "\n", fn option -> Enum.join(["#{option.label}: #{option.effect}" | Enum.map(option.tradeoffs, & &1.text)], "\n") end)

    fields = [
      title: request.title,
      why: request.why,
      unblocks: request.unblocks,
      if_unanswered: request.if_unanswered,
      question: request.question,
      recommendation_reason: request.recommendation_reason,
      options: options
    ]

    SecretScanner.reject_fields_if_secret_pattern(fields, context, "linear_request_human_action", opts)
  end

  # The settings of the repository the ticket's record belongs to, never the default repository's.
  defp human_actions_settings(repo_key, opts) do
    settings = Keyword.get_lazy(opts, :settings, fn -> Config.settings_for_repo!(repo_key) end)

    if settings.human_actions.enabled,
      do: {:ok, settings},
      else: {:error, :human_actions_disabled}
  end

  defp issue_identifier(%{issue: %{identifier: identifier}}) when is_binary(identifier), do: identifier
  defp issue_identifier(_context), do: nil

  # A question a person already answered is not asked again: the decisions on the ticket's record
  # (`SymphonyElixir.Decisions.stored/2`). An open question with the same title is the request
  # already asked, so nothing is asked or posted again.
  defp post_human_action(issue_id, repo_key, request, settings, opts) do
    ticket = {:ticket, repo_key, issue_id}

    case Decisions.find(Decisions.stored(%{id: issue_id}), request.title, request.question) do
      nil -> hold_request(ticket, open_request_titled(ticket, request.title, Keyword.get(opts, :run_id)), request, settings, opts)
      decision -> {:ok, already_decided(decision)}
    end
  end

  defp already_decided(decision) do
    %{
      "requested" => false,
      "reason" => "already_decided",
      "decision" => %{"question" => decision.question, "answer" => decision.answer, "scope" => decision.scope},
      "message" =>
        "A person already decided this question. Apply the recorded answer and carry on: it is part of the ticket's scope. " <>
          "Ask again only with a different question that the answer does not settle."
    }
  end

  # Nothing moves. A new request goes through the one writer (`DecisionRequest.ask/4`), which asks
  # the Question and posts the comment through this tool's Linear client, so the ticket keeps its
  # phase (the one its record holds) and the person answers it there. A request raised
  # from the CI Fix lane is the lane's `cannot_fix` verdict: the repair needs access or a secret,
  # which no run can supply, so the ticket waits for a person in place.
  #
  # An option with `back_to_review` carries its move as data (`DecisionMove.back_to_review/4`): the
  # pull request goes back to Code Review as it is, so picking it starts no rework run. It is refused
  # outside Rework.
  defp hold_request({:ticket, repo_key, issue_id} = ticket, open, request, settings, opts) do
    state = ticket_phase(issue_id)

    with {:ok, request} <- back_to_review_moves(request, state, settings),
         {:ok, result} <- ask_or_project(ticket, state, open, request, opts) do
      record_hold_verdict(repo_key, issue_id, state, settings)

      {:ok,
       result
       |> Map.put("state", state)
       |> Map.put("held", true)
       |> Map.put("hold", Projector.question_label())}
    end
  end

  # The ticket's phase as its record holds it.
  defp ticket_phase(issue_id) do
    with %{} = record <- RunStore.get_ticket_state(issue_id), do: TicketState.normalize(record).phase
  end

  defp back_to_review_moves(%{options: options} = request, state, settings) do
    case DecisionMove.with_back_to_review(options, state, settings.tracker.code_review_state) do
      {:ok, options} -> {:ok, %{request | options: options}}
      {:error, message} -> {:error, {:invalid_human_action, message}}
    end
  end

  # Best-effort, like every other ledger write: the question pauses the ticket either way.
  defp record_hold_verdict(repo_key, issue_id, state, settings) do
    case CiFix.hold_verdict(state, settings) do
      nil -> :ok
      verdict -> CiFix.record_verdict(repo_key, issue_id, verdict, %{})
    end
  end

  defp ask_or_project(_ticket, _state, %{id: question_id}, _request, _opts),
    do: {:ok, %{"requested" => false, "reason" => "already_open", "questionId" => question_id}}

  defp ask_or_project({:ticket, repo_key, issue_id} = ticket, state, nil, request, opts) do
    held = %{id: issue_id, state: state, repo_key: repo_key}

    # The request already passed `validate_human_action/1`, so the writer's error is the post's or
    # the question's, returned as the tool returned it before.
    # The question names the run that asked it, as a run on a host's does: a step pauses only on its own run's question.
    # It is asked at the step the run walks, so its answer (and a change to it) goes back to that step.
    run_id = Keyword.get(opts, :run_id)
    ask_opts = [post: &post_request(issue_id, &1, opts), asked_by: Map.put(@asking_run, :run_id, run_id), step: PhaseSteps.walking_step(issue_id, run_id)]

    # A question open before was asked before, its comment posted or waiting to be. While the pause
    # projector posts the comment, a question not open before is a new request.
    projected? = Projector.owns?() and not Questions.same_open?(ticket, request)

    case DecisionRequest.ask(held, request, ask_opts) do
      {:ok, result} -> {:ok, result}
      :ok when projected? -> {:ok, projected_request(ticket, request)}
      :ok -> {:ok, %{"requested" => false, "reason" => "already_open"}}
      {:error, {_step, reason}} -> {:error, reason}
    end
  end

  # The request the pause projector posts from the Question: whether its comment is on Linear yet,
  # or waits for the reconciler to post it.
  defp projected_request(ticket, request) do
    case Questions.open_asking(ticket, request) do
      %{id: id} -> %{"requested" => true, "questionId" => id, "posted" => Projector.commented?(ticket, id)}
      nil -> %{"requested" => true}
    end
  end

  # The open question on the ticket's record asked with this title, or nil. Another run's question
  # is not this run's request: it asks its own, which its step pauses on.
  defp open_request_titled(ticket, title, run_id) do
    title = Request.normalize_title(title)
    Enum.find(Questions.open(ticket), &(Request.normalize_title(&1.title) == title and not other_runs?(&1, run_id)))
  end

  defp other_runs?(%{asked_by: %{kind: :run} = asked_by}, run_id), do: Map.get(asked_by, :run_id) != run_id
  defp other_runs?(_question, _run_id), do: false

  # The comment the writer posts, rendered to say the ticket is not going anywhere.
  defp post_request(issue_id, body, opts) do
    with {:ok, linear_id} <- linear_issue(issue_id),
         {:ok, response} <- graphql(@add_comment_mutation, %{issueId: linear_id, body: body}, opts),
         {:ok, response} <- check_mutation_success(response, "commentCreate") do
      comment = get_in(response, ["data", "commentCreate", "comment"]) || %{}
      {:ok, %{"requested" => true, "commentId" => comment["id"], "url" => comment["url"]}}
    end
  end

  @doc """
  Withdraws open human-action requests on the current issue that are no longer needed: the open
  Questions on the ticket's record (`SymphonyElixir.Questions.withdraw/4`, every one or only the one
  titled `title`). Each withdrawal makes its projections follow: the `## Action withdrawn` reply
  with `reason` under its request comment, so the next human-action update drops it. A withdrawn
  Question no longer pauses the ticket, so once no open request is left the ticket continues in
  place. An issue with no open request is left as it is. The reason is refused when it holds a
  secret pattern.
  """
  @spec withdraw_human_action(context(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def withdraw_human_action(context, attrs, opts \\ []) when is_map(attrs) do
    with {:ok, issue_id} <- current_issue_id(context),
         {:ok, reason, title} <- validate_withdrawal(attrs),
         :ok <- SecretScanner.reject_fields_if_secret_pattern([reason: reason], context, "linear_withdraw_human_action", opts),
         {:ok, repo_key} <- TicketRepo.resolve(context),
         {:ok, _settings} <- human_actions_settings(repo_key, opts) do
      ticket = {:ticket, repo_key, issue_id}

      case withdraw_questions(ticket, reason, title) do
        [] ->
          {:ok, %{"withdrawn" => false, "reason" => "no_open_request"}}

        ids ->
          Keyword.get(opts, :refresh_human_actions, &HumanActions.refresh/0).()
          {:ok, %{"withdrawn" => true, "questionIds" => ids, "remaining" => length(Questions.open(ticket)), "state" => ticket_phase(issue_id)}}
      end
    end
  end

  defp withdraw_questions(ticket, reason, title) do
    for question <- Questions.open(ticket),
        is_nil(title) or Request.normalize_title(question.title) == Request.normalize_title(title),
        match?({:ok, _question}, Questions.withdraw(ticket, question.id, reason, by: @asking_run, cause: "superseded")),
        do: question.id
  end

  defp validate_withdrawal(attrs) do
    reason = Map.get(attrs, "reason")
    title = Map.get(attrs, "title")

    cond do
      not non_blank?(reason) -> {:error, {:invalid_human_action_withdrawal, "`reason` must be a non-blank string."}}
      not (is_nil(title) or non_blank?(title)) -> {:error, {:invalid_human_action_withdrawal, "`title` must be a non-blank string when given."}}
      true -> {:ok, reason, title}
    end
  end

  defp validate_project_update_fields(attrs) do
    body = Map.get(attrs, "body")
    health = Map.get(attrs, "health")

    cond do
      not is_binary(body) or String.trim(body) == "" -> {:error, :invalid_project_update_body}
      not (is_nil(health) or health in @project_update_healths) -> {:error, :invalid_project_update_health}
      true -> {:ok, body, health}
    end
  end

  defp post_project_update(issue_id, body, health, opts) do
    with {:ok, linear_id} <- linear_issue(issue_id),
         {:ok, scope} <- graphql(@project_update_scope_query, %{id: linear_id}, opts),
         {:ok, project_id} <- fetch_path(scope, ["data", "issue", "project", "id"], :issue_has_no_project),
         input = Map.reject(%{"projectId" => project_id, "body" => body, "health" => health}, fn {_key, value} -> is_nil(value) end),
         {:ok, response} <- graphql(@create_project_update_mutation, %{input: input}, opts) do
      check_mutation_success(response, "projectUpdateCreate")
    end
  end

  @doc """
  Creates a Linear document in the current issue's project, titled `<identifier> · <title>`, and
  attaches its URL to the current issue with the document id in the attachment's metadata, so
  later runs on the issue may read and edit it. An issue outside a project is refused. Title and
  content are refused when they hold a secret pattern. At most #{@document_cap_per_run} per run.
  """
  @spec create_document(context(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def create_document(context, attrs, opts \\ []) when is_map(attrs) do
    registry = Map.get(context, :comment_registry)

    with {:ok, issue_id} <- current_issue_id(context),
         {:ok, title} <- document_title_field(Map.get(attrs, "title")),
         {:ok, content} <- document_content_field(Map.get(attrs, "content")),
         :ok <- SecretScanner.reject_fields_if_secret_pattern([title: title, content: content], context, "linear_create_document", opts),
         {:ok, scope} <- document_scope(issue_id, opts),
         {:ok, project_id} <- fetch_path(scope, ["project", "id"], :document_issue_has_no_project),
         :ok <- CommentRegistry.reserve_document(registry, @document_cap_per_run) do
      input = %{"projectId" => project_id, "title" => document_title(scope, title), "content" => content}

      case create_project_document(input, opts) do
        {:ok, document} ->
          CommentRegistry.record_document(registry, document["id"])
          attach_document(issue_id, document, opts)

        {:error, _reason} = error ->
          CommentRegistry.release_document(registry)
          error
      end
    end
  end

  @doc """
  Replaces the content, and the title when given, of a document the current issue's runs created:
  one this run created, or one an attachment on the issue marks as created for it. Any other
  document is refused before anything is written, as are content copied from a cut read and
  fields holding a secret pattern. The title keeps the `<identifier> · ` prefix.
  """
  @spec update_document(context(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def update_document(context, attrs, opts \\ []) when is_map(attrs) do
    with {:ok, issue_id} <- current_issue_id(context),
         {:ok, document_id} <- document_id_field(Map.get(attrs, "document_id")),
         {:ok, title} <- optional_document_title(Map.get(attrs, "title")),
         {:ok, content} <- document_content_field(Map.get(attrs, "content")),
         :ok <- reject_truncated_document(content),
         :ok <- SecretScanner.reject_fields_if_secret_pattern([title: title, content: content], context, "linear_update_document", opts),
         {:ok, scope} <- document_scope(issue_id, opts),
         :ok <- verify_document_owner(scope, context, document_id),
         input = document_update_input(scope, title, content),
         {:ok, response} <- graphql(@update_document_mutation, %{id: document_id, input: input}, opts),
         {:ok, response} <- check_mutation_success(response, "documentUpdate") do
      document = get_in(response, ["data", "documentUpdate", "document"]) || %{}
      {:ok, %{"document" => Map.merge(%{"id" => document_id}, document_summary(document)), "contentLength" => String.length(content)}}
    end
  end

  @doc """
  Without a `document_id`, lists the documents the current issue's runs created (id, title, url).
  With one, reads that document, its content secret-redacted and wrapped as untrusted text. Any
  other document is refused before it is read.

  With `parent_documents: true` (a QA pass, whose design usually sits on the parent), the
  documents the parent's runs created are readable too: the list returns them as
  `parentDocuments`, next to the parent's identifier. Writing stays limited to the issue's own
  documents (`update_document/3`).
  """
  @spec get_document(context(), String.t() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def get_document(context, document_id, opts \\ []) do
    if is_nil(document_id),
      do: list_issue_documents(context, opts),
      else: read_issue_document(context, document_id, opts)
  end

  defp list_issue_documents(context, opts) do
    with {:ok, issue_id} <- current_issue_id(context),
         {:ok, scope} <- readable_document_scope(issue_id, opts),
         owned = owned_document_ids(scope, context),
         parent_ids = parent_document_ids(scope) -- owned,
         {:ok, documents} <- list_documents(owned ++ parent_ids, opts) do
      documents = Enum.map(documents, fn document -> wrap_string_field(document, "title", &PromptSafety.linear_document_title/1) end)
      {parent_documents, own_documents} = Enum.split_with(documents, &(&1["id"] in parent_ids))
      {:ok, put_parent_documents(%{"documents" => own_documents}, scope, parent_documents, opts)}
    end
  end

  defp put_parent_documents(listing, scope, parent_documents, opts) do
    if Keyword.get(opts, :parent_documents, false),
      do: Map.merge(listing, %{"parent" => get_in(scope, ["parent", "identifier"]), "parentDocuments" => parent_documents}),
      else: listing
  end

  defp read_issue_document(context, document_id, opts) do
    with {:ok, issue_id} <- current_issue_id(context),
         {:ok, document_id} <- document_id_field(document_id),
         {:ok, scope} <- readable_document_scope(issue_id, opts),
         :ok <- verify_document_readable(scope, context, document_id),
         {:ok, body} <- signed_graphql(@document_query, %{id: document_id}, opts),
         {:ok, document} <- fetch_path(body, ["data", "document"], :document_not_found) do
      {:ok, wrap_document(document, context, opts)}
    end
  end

  defp readable_document_scope(issue_id, opts) do
    if Keyword.get(opts, :parent_documents, false),
      do: issue_scope(@readable_document_scope_query, issue_id, opts),
      else: document_scope(issue_id, opts)
  end

  defp document_scope(issue_id, opts), do: issue_scope(@document_scope_query, issue_id, opts)

  defp issue_scope(query, issue_id, opts) do
    with {:ok, linear_id} <- linear_issue(issue_id),
         {:ok, body} <- graphql(query, %{id: linear_id, first: @document_attachment_first}, opts) do
      fetch_path(body, ["data", "issue"], :issue_not_found)
    end
  end

  defp document_title_field(title) do
    if non_blank?(title) and String.length(String.trim(title)) <= @title_max_length,
      do: {:ok, String.trim(title)},
      else: {:error, :invalid_document_title}
  end

  defp optional_document_title(nil), do: {:ok, nil}
  defp optional_document_title(title), do: document_title_field(title)

  defp document_content_field(content), do: if(non_blank?(content), do: {:ok, content}, else: {:error, :invalid_document_content})

  defp document_id_field(document_id),
    do: if(non_blank?(document_id), do: {:ok, String.trim(document_id)}, else: {:error, :invalid_document_id})

  # Content copied from a cut read would replace the stored document with its truncated text.
  defp reject_truncated_document(content) do
    if PromptSafety.truncated?(content), do: {:error, :truncated_document_content}, else: :ok
  end

  # A title that already carries the prefix keeps a single one.
  defp document_title(%{"identifier" => identifier}, title) do
    prefix = identifier <> @document_title_separator
    if String.starts_with?(title, prefix), do: title, else: prefix <> title
  end

  defp document_update_input(_scope, nil, content), do: %{"content" => content}
  defp document_update_input(scope, title, content), do: %{"title" => document_title(scope, title), "content" => content}

  defp create_project_document(input, opts) do
    with {:ok, response} <- graphql(@create_document_mutation, %{input: input}, opts),
         {:ok, response} <- check_mutation_success(response, "documentCreate") do
      case get_in(response, ["data", "documentCreate", "document"]) do
        %{"id" => id} = document when is_binary(id) -> {:ok, document}
        _ -> {:error, :document_not_returned}
      end
    end
  end

  # The document exists by then, so its slot stays used and this run may still edit it.
  defp attach_document(issue_id, document, opts) do
    input = %{
      "issueId" => issue_id,
      "url" => document["url"],
      "title" => document["title"],
      "metadata" => %{@document_metadata_key => document["id"]}
    }

    with {:ok, linear_id} <- linear_issue(issue_id),
         {:ok, response} <- graphql(@attach_document_mutation, %{input: %{input | "issueId" => linear_id}}, opts),
         {:ok, _response} <- check_mutation_success(response, "attachmentCreate") do
      {:ok, %{"document" => document_summary(document), "attached" => true}}
    else
      {:error, reason} -> {:error, {:document_attach_failed, document_summary(document), reason}}
    end
  end

  defp document_summary(document), do: Map.take(document, ["id", "title", "url"])

  defp verify_document_owner(scope, context, document_id) do
    if document_id in owned_document_ids(scope, context),
      do: :ok,
      else: {:error, {:document_not_owned_by_issue, document_id}}
  end

  defp verify_document_readable(scope, context, document_id) do
    if document_id in parent_document_ids(scope),
      do: :ok,
      else: verify_document_owner(scope, context, document_id)
  end

  # The documents this run created, plus the ones the issue's attachments mark as created for it.
  defp owned_document_ids(scope, context) do
    Enum.uniq(attached_document_ids(scope) ++ CommentRegistry.document_ids(Map.get(context, :comment_registry)))
  end

  # Only a scope read with `parent_documents: true` carries the parent.
  defp parent_document_ids(scope), do: scope |> Map.get("parent") |> attached_document_ids() |> Enum.uniq()

  defp attached_document_ids(nil), do: []

  defp attached_document_ids(scope) do
    for %{"metadata" => %{@document_metadata_key => document_id}} <- get_in(scope, ["attachments", "nodes"]) || [],
        is_binary(document_id),
        do: document_id
  end

  defp list_documents([], _opts), do: {:ok, []}

  defp list_documents(document_ids, opts) do
    with {:ok, body} <- graphql(@documents_query, %{ids: document_ids, first: length(document_ids)}, opts) do
      fetch_path(body, ["data", "documents", "nodes"], [])
    end
  end

  defp wrap_document(document, context, opts) do
    document
    |> redact_string_field("content", context, "linear_get_document", opts)
    |> wrap_string_field("content", &PromptSafety.linear_document_content/1)
    |> wrap_string_field("title", &PromptSafety.linear_document_title/1)
  end

  @doc """
  Writes the Symphony summary block at the end of the current issue's description: the status, the
  link to the review brief the ticket's record holds (`write_review_brief/3`), the artifact links,
  and one new changelog entry dated today (UTC) on top of the ones the block holds, with a line for each push and verdict on the ticket's history
  (`IssueSummary.event_entries/1`), capped. The description is never read from Linear: the block is
  set in the description Symphony last wrote, else the one the record took at filing
  (`SymphonyElixir.TicketDescription`), and the whole text is written and kept on the record. That
  build and write hold the description's lock (`SymphonyElixir.DescriptionLock`), so the projector,
  which writes the same description, never writes between them. Fields holding a
  secret pattern are refused before any Linear call. A description Linear could not be given (Linear
  out of reach, or the ticket's Linear issue not created yet) is `kept`: the record holds it with a
  `:description` mark, and the reconciler writes it.
  """
  @spec update_issue_summary(context(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def update_issue_summary(context, attrs, opts \\ []) when is_map(attrs) do
    with {:ok, issue_id} <- current_issue_id(context),
         {:ok, summary} <- IssueSummary.new(attrs),
         :ok <- SecretScanner.reject_fields_if_secret_pattern(summary_secret_fields(summary), context, "linear_update_issue_summary", opts) do
      # The projector writes the same description, so the read and the write are one turn at it.
      DescriptionLock.locked(issue_id, fn -> write_issue_summary(issue_id, summary, opts) end)
    end
  end

  # The description is built from the record (`TicketDescription`), never read from Linear, and
  # kept on it once written. A ticket with no record, or a store that can't be read, writes nothing.
  defp write_issue_summary(issue_id, summary, opts) do
    store = Keyword.get(opts, :store, RunStore)
    record = store.get_ticket_state(issue_id)

    with {:ok, base} <- TicketDescription.base(record),
         summary = %{summary | review_brief: review_brief_url(record)},
         {:ok, description} <- IssueSummary.put(base, summary, Keyword.get_lazy(opts, :today, &Date.utc_today/0), IssueSummary.history(issue_id)),
         {:ok, written} <- write_or_keep_description(issue_id, description, store, opts) do
      case written do
        %{"result" => "kept"} -> {:ok, written}
        response -> {:ok, %{"issue" => get_in(response, ["data", "issueUpdate", "issue"]), "descriptionLength" => String.length(description)}}
      end
    end
  end

  defp review_brief_url(record) do
    with %{url: url} <- TicketState.normalize(record).review_brief, do: url
  end

  # Linear's answer to the write, or, when Linear could not be given it, that Symphony keeps it.
  defp write_or_keep_description(issue_id, description, store, opts) do
    with {:error, reason} = error <- write_description(issue_id, description, store, opts) do
      if keep_for_linear?(issue_id, reason), do: keep_description(issue_id, description, reason, store), else: error
    end
  end

  defp keep_description(issue_id, description, reason, store) do
    with :ok <- TicketDescription.remember(issue_id, description, store),
         do: {:ok, kept_for_linear(issue_id, :description, reason)}
  end

  defp write_description(issue_id, description, store, opts) do
    with {:ok, linear_id} <- linear_issue(issue_id),
         variables = %{id: linear_id, description: description},
         {:ok, response} <- graphql(@update_issue_description_mutation, variables, opts),
         {:ok, response} <- check_mutation_success(response, "issueUpdate") do
      _ = TicketDescription.remember(issue_id, description, store)
      {:ok, response}
    end
  end

  @doc """
  Records which test proves each walkthrough step the implementer covered: one `evidence` event
  per step on the current ticket's history, with `proof` (the step and the test), through
  `SymphonyElixir.AgentTools.TicketLedger.record/2`, so Symphony fills the run, phase and head. The
  proofs are checked against the `## User walkthrough` of the description the ticket was filed with,
  as Symphony's record of the ticket holds it (`SymphonyElixir.Walkthrough.check_proofs/2`); nothing
  is read from Linear, and a ticket whose record holds no walkthrough has its proofs refused. The
  description's `Proved by:` block is then rendered from the events by the projector's description
  pass. A test naming a check, a step the walkthrough lacks, and a step its author marked
  `Proved by: QA` are refused before anything is recorded; a test holding a secret pattern before
  anything else.

  On a groomed ticket (`SymphonyElixir.TicketJourney`) each proof names a check of the plan by its
  id (`check`) instead of a step: it is recorded as a `check.proved` (`by: test`), nothing is read
  from Linear, and a check the plan lacks or gives to QA is refused.
  """
  @spec record_walkthrough_proofs(context(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def record_walkthrough_proofs(context, attrs, opts \\ []) when is_map(attrs) do
    proofs = Map.get(attrs, "proofs")

    with {:ok, issue_id} <- current_issue_id(context),
         :ok <- SecretScanner.reject_fields_if_secret_pattern(proof_secret_fields(proofs), context, "linear_record_walkthrough_proofs", opts) do
      if TicketJourney.groomed?(issue_id),
        do: record_check_proofs(context, issue_id, proofs),
        else: record_step_proofs(context, issue_id, proofs)
    end
  end

  defp record_step_proofs(context, issue_id, proofs) do
    with {:ok, repo_key} <- TicketRepo.resolve(context),
         {:ok, entries} <- Walkthrough.check_proofs(filed_description(issue_id), proofs),
         payloads = Enum.map(entries, &{"step #{&1.step}", %{"caption" => proof_caption(&1), "proof" => Map.put(&1.proof, "step", &1.step)}}),
         {:ok, events} <- record_proofs(context, "evidence", payloads) do
      project_proofs(repo_key, issue_id)
      {:ok, %{"events" => events, "steps" => Enum.map(entries, & &1.step)}}
    end
  end

  # The description the ticket was filed with, as its record holds it (`SymphonyElixir.TicketState`):
  # its walkthrough is the one the proofs prove. Nil when the record holds none.
  defp filed_description(issue_id) do
    with %{} = record <- RunStore.get_ticket_state(issue_id), do: TicketState.normalize(record).description
  end

  # A groomed ticket's proofs name checks of its plan (`SymphonyElixir.TicketJourney.check_proofs/2`):
  # each is a `check.proved` (`by: test`), and the description is never read.
  defp record_check_proofs(context, issue_id, proofs) do
    with {:ok, entries} <- TicketJourney.check_proofs(issue_id, proofs),
         payloads = Enum.map(entries, &{"check #{&1.check_id}", Map.merge(&1.proof, %{"check_id" => &1.check_id, "by" => "test"})}),
         {:ok, events} <- record_proofs(context, "check.proved", payloads) do
      {:ok, %{"events" => events, "checks" => Enum.map(entries, & &1.check_id)}}
    end
  end

  # Every proof is judged before any is recorded, so a refused call records none of them
  # (`SymphonyElixir.AgentTools.TicketLedger.check_proofs/3`).
  defp record_proofs(context, type, payloads) do
    with {:ok, checked} <- TicketLedger.check_proofs(context, type, payloads),
         do: Enum.reduce_while(checked, {:ok, []}, &record_proof(context, type, &1, &2))
  end

  defp record_proof(context, type, payload, {:ok, events}) do
    case TicketLedger.record(context, %{"type" => type, "payload" => payload}) do
      {:ok, %{"event" => event}} -> {:cont, {:ok, events ++ [event]}}
      {:error, _reason} = error -> {:halt, error}
    end
  end

  # The description's `Proved by:` block is rendered from the proof events, in the pause
  # projector's description pass (`SymphonyElixir.Pauses.Projector`). The proofs are recorded already, so a
  # projection that fails is retried by the reconciler and never fails the call.
  defp project_proofs(repo_key, issue_id) do
    Projector.project_now({:ticket, repo_key, issue_id})
  end

  @proof_caption_test_max 400
  defp proof_caption(%{step: step, proof: proof}), do: "Walkthrough step #{step} is proved by #{proof |> CheckProof.text() |> to_string() |> String.slice(0, @proof_caption_test_max)}"

  defp proof_secret_fields(proofs) do
    for %{} = proof <- List.wrap(proofs), %{} = named <- [proof | List.wrap(proof["tests"])], key <- ["test", "file", "name"], is_binary(named[key]), do: {:test, named[key]}
  end

  defp summary_secret_fields(summary) do
    links = Enum.flat_map(summary.artifacts, &[artifact_label: &1.label, artifact_url: &1.url])
    [status: summary.status, changelog_entry: summary.entry] ++ links
  end

  defp validate_subissue_fields(attrs) do
    title = Map.get(attrs, "title")
    description = Map.get(attrs, "description")
    priority = Map.get(attrs, "priority")
    blocked_by = Map.get(attrs, "blocked_by") || []

    cond do
      not is_binary(title) or String.trim(title) == "" -> {:error, :invalid_subissue_title}
      not is_binary(description) -> {:error, :invalid_subissue_description}
      not (is_nil(priority) or priority in 0..4) -> {:error, :invalid_subissue_priority}
      not valid_blocked_by?(blocked_by) -> {:error, :invalid_subissue_blocked_by}
      true -> {:ok, String.trim(title), description, priority, normalize_identifiers(blocked_by)}
    end
  end

  defp valid_blocked_by?(blocked_by) do
    is_list(blocked_by) and Enum.all?(blocked_by, &(is_binary(&1) and String.trim(&1) != ""))
  end

  defp normalize_identifiers(identifiers) do
    identifiers |> Enum.map(&(&1 |> String.trim() |> String.upcase())) |> Enum.uniq()
  end

  # The child is created in Symphony's record (`SymphonyElixir.TicketCreation.file/2`), scoped from
  # the current issue's record: its team, project, assignee and priority, under it, with its sibling
  # dependencies stored with it. Its Linear issue is created from the record afterwards, so the
  # answer names the Symphony identifier and no URL while that copy is behind.
  defp create_child_issue(issue_id, {title, description, priority, blocked_by}, placement, {registry, repo_key}, opts) do
    with {:ok, parent} <- current_record(issue_id),
         {:ok, blockers} <- resolve_blockers(blocked_by, parent, registry),
         from = parent.issue_identifier || parent.issue_id,
         fields = %{
           repo: repo_key,
           title: title,
           ask: description,
           priority: priority || parent.priority,
           team: parent.team,
           project: parent.project,
           assignee: parent.assignee,
           parent: %{identifier: from, title: parent.title},
           depends_on: Enum.map(blockers, &{elem(&1, 1), :done}),
           ask_opts: [source: "parent", from: from, idempotency: "ask.recorded:parent"]
         },
         {:ok, record} <- filed_child(fields, opts) do
      identifier = record.issue_identifier
      CommentRegistry.record_subissue(registry, issue_id, title, identifier, record.issue_id)
      issue = %{"id" => record.issue_id, "identifier" => identifier, "url" => nil, "state" => %{"name" => @todo_state}, "blockedBy" => Enum.map(blockers, &elem(&1, 0))}
      block_current_issue(%{"issue" => issue}, placement, {identifier, record.issue_id}, parent)
    end
  end

  defp current_record(issue_id) do
    case RunStore.get_ticket_state(issue_id) do
      %{} = record -> {:ok, TicketState.normalize(record)}
      _none -> {:error, :issue_not_found}
    end
  end

  defp filed_child(fields, opts) do
    case TicketCreation.file(fields, Keyword.get(opts, :creation, [])) do
      {:ok, record} -> {:ok, record}
      {:error, {_kind, message}} -> {:error, {:subissue_not_created, message}}
    end
  end

  # A split-off child holds the issue that filed it: the issue depends on the child, so the
  # `:depends_on` dispatch gate holds it until the child is done and then lets it continue. An epic
  # review's follow-up holds nothing here.
  defp block_current_issue(response, :by_current_issue, {identifier, new_id}, parent) do
    current = parent.issue_identifier || parent.issue_id

    case depend_on(parent.issue_id, [{identifier, new_id}]) do
      :ok -> {:ok, put_in(response, ["issue", "blocks"], [current])}
      {:error, {:add_blocked_by_failed, _blocker, why}} -> {:error, {:split_link_failed, identifier, current, why}}
    end
  end

  defp block_current_issue(response, :follow_up, _created, _parent), do: {:ok, response}

  # Only siblings may block the new sub-issue: the current issue's sub-tickets (the records that name
  # it as parent), plus the ones this run created.
  defp resolve_blockers([], _parent, _registry), do: {:ok, []}

  defp resolve_blockers(identifiers, parent, registry) do
    records = with({:error, _reason} <- RunStore.list_all_ticket_states(), do: []) |> List.wrap() |> Enum.map(&TicketState.normalize/1)

    siblings =
      records
      |> TicketState.sub_tickets(parent.issue_identifier)
      |> Enum.filter(&(is_binary(&1.identifier) and is_binary(&1.id)))
      |> Map.new(&{&1.identifier, &1.id})
      |> Map.merge(CommentRegistry.created_subissues(registry))

    case Enum.reject(identifiers, &Map.has_key?(siblings, &1)) do
      [] -> {:ok, Enum.map(identifiers, &{&1, Map.fetch!(siblings, &1)})}
      unknown -> {:error, {:blocked_by_not_sibling, unknown, siblings |> Map.keys() |> Enum.sort()}}
    end
  end

  defp resolve_state_id(context, repo_key, issue_id, state_name_or_id, opts) do
    normalized = String.trim(state_name_or_id)

    if normalized == "" do
      {:error, :invalid_state}
    else
      guard_team_state(context, repo_key, issue_id, normalized, opts)
    end
  end

  defp guard_team_state(context, repo_key, issue_id, normalized, opts) do
    with {:ok, state, issue} <- lookup_team_state(issue_id, normalized, opts) do
      # The guard reads the settings of the ticket's own repository, never the default one's.
      settings = Keyword.get_lazy(opts, :settings, fn -> Config.settings_for_repo!(repo_key) end)
      ticket = %{ticket: {:ticket, repo_key, issue_id}, issue_identifier: issue_identifier(context)}
      guard_state(state, settings, issue, ticket)
    end
  end

  # The guard's answer decides what the tool does: a state the issue moves to, a hold that pauses it
  # in place, or the refusal the tool passes back. A resolved move carries what recording its signal
  # needs: the state it came from, the state it goes to, the repo key and the lane verdict the move
  # means (nil for every move but a CI Fix ticket's own request to `Rework`). A block report pauses
  # the ticket named in `ticket` through the guard.
  defp guard_state(state, settings, issue, ticket) do
    from_state = get_in(issue, ["state", "name"])

    ctx =
      Map.merge(ticket, %{
        settings: settings,
        from_state: from_state,
        open_blockers: DependsOn.open_identifiers(current_id(ticket))
      })

    case TransitionGuard.resolve_request(state, ctx) do
      {:ok, resolved} -> {:ok, {:state, resolved["id"]}, move_details(from_state, resolved, settings)}
      {:hold, _kind, _attrs} = hold -> hold
      {:error, _reason} = error -> error
    end
  end

  defp move_details(from_state, resolved, settings) do
    %{
      from: from_state,
      to: resolved["name"],
      fix_verdict: CiFix.verdict_for_move(from_state, resolved["name"], settings)
    }
  end

  # UUIDs are resolved against the team states too, so the target's name is known before the
  # human-only check runs.
  defp lookup_team_state(issue_id, name_or_id, opts) do
    matches? =
      if Regex.match?(@uuid_pattern, name_or_id),
        do: &state_id_matches?(&1, name_or_id),
        else: &state_name_matches?(&1, name_or_id)

    with {:ok, linear_id} <- linear_issue(issue_id),
         {:ok, body} <- graphql(@team_states_query, %{id: linear_id}, opts),
         {:ok, states} <- fetch_path(body, ["data", "issue", "team", "states", "nodes"], []) do
      case Enum.find(states, matches?) do
        %{"id" => _} = state ->
          {:ok, state, get_in(body, ["data", "issue"])}

        _ ->
          available = states |> Enum.map(& &1["name"]) |> Enum.reject(&is_nil/1)
          {:error, {:state_not_found, available}}
      end
    end
  end

  defp current_id(%{ticket: {:ticket, _repo_key, issue_id}}), do: issue_id

  defp state_id_matches?(state, state_id) do
    String.downcase(to_string(state["id"])) == String.downcase(state_id)
  end

  defp state_name_matches?(state, name) do
    String.downcase(to_string(state["name"])) == String.downcase(name)
  end

  defp request_file_upload(path, opts) do
    make_public = Keyword.get(opts, :make_public, false) == true

    with {:ok, %File.Stat{size: size}} <- file_stat(path),
         :ok <- validate_file_upload_policy(path, size, make_public, opts),
         {:ok, body} <-
           graphql(
             @file_upload_mutation,
             %{filename: Path.basename(path), contentType: content_type(path), size: size, makePublic: make_public},
             opts
           ),
         {:ok, upload_file} <- fetch_path(body, ["data", "fileUpload", "uploadFile"], :upload_not_available) do
      case get_in(body, ["data", "fileUpload", "success"]) do
        false -> {:error, {:linear_mutation_failed, "fileUpload", body}}
        _ -> {:ok, upload_file}
      end
    end
  end

  defp validate_file_upload_policy(path, size, true, opts) do
    max_bytes = Keyword.get(opts, :max_public_upload_bytes, @public_file_upload_max_bytes)

    with :ok <- reject_sensitive_upload_filename(path, true),
         :ok <- validate_public_upload_extension(path, opts) do
      if size > max_bytes do
        {:error, {:file_upload_too_large, %{actual_bytes: size, max_bytes: max_bytes, make_public: true}}}
      else
        :ok
      end
    end
  end

  defp validate_file_upload_policy(path, size, false, opts) do
    max_bytes = Keyword.get(opts, :max_private_upload_bytes, @private_file_upload_max_bytes)

    with :ok <- reject_sensitive_upload_filename(path, false) do
      if size > max_bytes do
        {:error, {:file_upload_too_large, %{actual_bytes: size, max_bytes: max_bytes, make_public: false}}}
      else
        :ok
      end
    end
  end

  defp reject_sensitive_upload_filename(path, make_public) do
    basename = Path.basename(path)

    if SensitivePath.sensitive_basename?(basename) do
      {:error, {sensitive_upload_error(make_public), basename}}
    else
      :ok
    end
  end

  defp sensitive_upload_error(true), do: :public_upload_denied_sensitive_filename
  defp sensitive_upload_error(false), do: :private_upload_denied_sensitive_filename

  defp validate_public_upload_extension(path, opts) do
    extension = path |> Path.extname() |> String.downcase()
    allowed_extensions = public_upload_extensions(opts)

    if extension != "" and extension in allowed_extensions do
      :ok
    else
      {:error, {:public_extension_not_allowed, extension}}
    end
  end

  defp public_upload_extensions(opts) do
    case Keyword.get_lazy(opts, :settings, &Config.settings!/0) do
      %Schema{workspace: %{attachments: %Attachments{public_upload_extensions: extensions}}} ->
        extensions

      _settings ->
        Attachments.default_public_upload_extensions()
    end
  end

  defp put_upload(contents, %{"uploadUrl" => upload_url} = upload, content_type, opts) when is_binary(upload_url) do
    upload_client = Keyword.get(opts, :upload_client, &Req.put/2)

    headers =
      upload
      |> Map.get("headers", [])
      |> Enum.map(fn %{"key" => key, "value" => value} -> {key, value} end)
      |> ensure_content_type_header(content_type)

    case Client.storage(:upload, fn -> upload_client.(upload_url, headers: headers, body: contents) end) do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      {:ok, %{status: status, body: body}} -> {:error, {:file_upload_status, status, body}}
      {:error, reason} -> {:error, {:file_upload_failed, reason}}
    end
  end

  defp put_upload(_contents, _upload, _content_type, _opts), do: {:error, :upload_url_missing}

  defp ensure_content_type_header(headers, content_type) do
    if Enum.any?(headers, fn {key, _value} -> String.downcase(to_string(key)) == "content-type" end) do
      headers
    else
      headers ++ [{"content-type", content_type}]
    end
  end

  defp file_stat(path) do
    case File.stat(path) do
      {:ok, %File.Stat{} = stat} -> {:ok, stat}
      {:error, reason} -> {:error, {:file_stat_failed, reason}}
    end
  end

  defp file_read(path) do
    case File.read(path) do
      {:ok, contents} -> {:ok, contents}
      {:error, reason} -> {:error, {:file_read_failed, reason}}
    end
  end

  defp upload_asset_url(%{"assetUrl" => asset_url}) when is_binary(asset_url) and asset_url != "", do: {:ok, asset_url}
  defp upload_asset_url(_upload), do: {:error, :asset_url_missing}

  defp content_type(path), do: MIME.from_path(path)

  # A filed ticket's title, description and comments are not what a run reads: its ask, plan and
  # history are Symphony's record (`ticket_plan`, `ticket_events`). The reads select none of them,
  # and drop them at any depth all the same.
  defp without_ticket_text(%{} = map),
    do: map |> Map.drop(["title", "description", "comments"]) |> Map.new(fn {key, value} -> {key, without_ticket_text(value)} end)

  defp without_ticket_text(list) when is_list(list), do: Enum.map(list, &without_ticket_text/1)
  defp without_ticket_text(value), do: value

  defp wrap_issue(issue) when is_map(issue), do: put_assignee_id(issue)
  defp wrap_issue(issue), do: issue

  defp put_assignee_id(%{"assignee" => %{"id" => assignee_id}} = issue) when is_binary(assignee_id) do
    Map.put_new(issue, "assignee_id", assignee_id)
  end

  defp put_assignee_id(issue), do: issue

  defp wrap_comment(comment, context, tool, opts) when is_map(comment) do
    comment
    |> redact_string_field("body", context, tool, opts)
    |> wrap_string_field("body", &PromptSafety.linear_issue_comment_body/1)
  end

  defp wrap_comment(comment, _context, _tool, _opts), do: comment

  # A comment opening with `Decision:` or `Ruling:` reads as a person's ruling. Symphony records none
  # (answers come from the Director), but agents post as the operator's Linear user, so an agent
  # may still not write one. Nor may it write a grant
  # that unlocks a protected path (`PathUnlock`), which a reply under a decision request would
  # record as the person's answer.
  defp reject_ruling(body) do
    cond do
      Decisions.ruling?(body) -> {:error, :ruling_comment_body}
      PathUnlock.grant_text?(body) -> {:error, :path_unlock_grant_text}
      true -> :ok
    end
  end

  # A sub-issue's description may not hold text that reads as a grant: no description grants one,
  # and an agent posts as the operator.
  defp reject_unlock_grant(text) do
    if PathUnlock.grant_text?(text), do: {:error, :path_unlock_grant_text}, else: :ok
  end

  # A body copied from a cut read would replace the stored comment with its truncated text.
  defp reject_truncated_body(body) do
    if PromptSafety.truncated?(body), do: {:error, :truncated_comment_body}, else: :ok
  end

  defp redact_string_field(map, key, context, tool, opts) when is_map(map) and is_binary(key) do
    case Map.fetch(map, key) do
      {:ok, value} when is_binary(value) ->
        {redacted, patterns} = SecretScanner.redact(value)
        SecretScanner.audit_redaction(patterns, context, tool, key, opts)
        Map.put(map, key, redacted)

      _missing_or_non_string ->
        map
    end
  end

  defp wrap_string_field(map, key, fun) when is_map(map) and is_binary(key) and is_function(fun, 1) do
    case Map.fetch(map, key) do
      {:ok, value} when is_binary(value) -> Map.put(map, key, fun.(value))
      _ -> map
    end
  end

  defp verify_comment_owner(context, comment_id) do
    if CommentRegistry.owned?(Map.get(context, :comment_registry), comment_id) do
      :ok
    else
      {:error, :comment_not_owned_by_run}
    end
  end

  defp normalize_limit(nil), do: {:ok, @comment_limit_default}

  defp normalize_limit(limit) when is_integer(limit) and limit > 0 do
    {:ok, min(limit, @comment_limit_max)}
  end

  defp normalize_limit(_limit), do: {:error, :invalid_limit}

  defp validate_url(url, opts) do
    trimmed = String.trim(url)
    uri = URI.parse(trimmed)

    if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" do
      host = String.downcase(uri.host)
      allowed_hosts = attachment_allowed_hosts(opts)

      if host in allowed_hosts do
        {:ok, trimmed}
      else
        {:error, {:host_not_allowed, host}}
      end
    else
      {:error, :invalid_url}
    end
  end

  defp attachment_allowed_hosts(opts) do
    opts
    |> Keyword.get_lazy(:settings, &Config.settings!/0)
    |> get_in([Access.key(:workspace), Access.key(:attachments), Access.key(:allowed_hosts)])
    |> normalize_allowed_hosts()
  end

  defp normalize_allowed_hosts(hosts) when is_list(hosts) do
    hosts
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.map(&String.downcase/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> case do
      [] -> @default_attachment_allowed_hosts
      normalized -> normalized
    end
  end

  defp normalize_allowed_hosts(_hosts), do: @default_attachment_allowed_hosts

  defp normalize_title(nil), do: {:ok, nil}

  defp normalize_title(title) when is_binary(title) do
    trimmed = String.trim(title)

    cond do
      trimmed == "" -> {:ok, nil}
      String.length(trimmed) <= @title_max_length -> {:ok, trimmed}
      true -> {:error, :title_too_long}
    end
  end

  defp normalize_title(_title), do: {:error, :invalid_title}

  defp validate_workspace_file(local_path, workspace) do
    expanded_path = Path.expand(local_path, workspace)

    with {:ok, canonical_workspace} <- PathSafety.canonicalize(workspace),
         {:ok, canonical_path} <- PathSafety.canonicalize(expanded_path),
         :ok <- ensure_inside_workspace(canonical_path, canonical_workspace),
         :ok <- ensure_regular_file(canonical_path) do
      {:ok, canonical_path}
    end
  end

  defp ensure_inside_workspace(path, workspace) do
    workspace_prefix = workspace <> "/"

    if path == workspace or String.starts_with?(path, workspace_prefix) do
      :ok
    else
      {:error, :path_outside_workspace}
    end
  end

  defp ensure_regular_file(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular}} -> :ok
      {:ok, _stat} -> {:error, :not_regular_file}
      {:error, reason} -> {:error, {:file_stat_failed, reason}}
    end
  end

  defp viewer_id(opts) do
    with {:ok, body} <- graphql(@viewer_query, %{}, opts) do
      fetch_path(body, ["data", "viewer", "id"], :viewer_not_found)
    end
  end

  defp current_issue_id(%{issue_id: issue_id}) when is_binary(issue_id) and issue_id != "", do: {:ok, issue_id}
  defp current_issue_id(%{issue: %Issue{id: issue_id}}) when is_binary(issue_id) and issue_id != "", do: {:ok, issue_id}
  defp current_issue_id(%{issue: %{id: issue_id}}) when is_binary(issue_id) and issue_id != "", do: {:ok, issue_id}
  defp current_issue_id(%{issue: %{"id" => issue_id}}) when is_binary(issue_id) and issue_id != "", do: {:ok, issue_id}
  defp current_issue_id(_context), do: {:error, :missing_current_issue}

  # The Linear issue of the ticket `issue_id`, by its `linear` reference (`TicketRecord.linear_id/2`):
  # a ticket with none has no issue in Linear, and the tool makes no Linear call for it.
  defp linear_issue(issue_id) do
    case TicketRecord.linear_id(issue_id) do
      {:ok, linear_id} -> {:ok, linear_id}
      :none -> {:error, :no_linear_reference}
    end
  end

  defp workspace(%{workspace: workspace}) when is_binary(workspace) and workspace != "", do: {:ok, workspace}
  defp workspace(_context), do: {:error, :missing_workspace}

  # Reads whose descriptions and comments reach the agent get pre-signed upload URLs, so the
  # agent can download attached images and files without Linear's key. Each read signs afresh.
  defp signed_graphql(query, variables, opts), do: graphql(query, variables, opts, sign_file_urls: true)

  defp graphql(query, variables, opts, client_opts \\ []) do
    linear_client = Keyword.get(opts, :linear_client, &Client.graphql/3)

    with {:ok, body} <- linear_client.(query, variables, client_opts) do
      case body do
        %{"errors" => errors} when is_list(errors) and errors != [] -> {:error, {:linear_graphql_errors, errors}}
        %{errors: errors} when is_list(errors) and errors != [] -> {:error, {:linear_graphql_errors, errors}}
        body -> {:ok, body}
      end
    end
  end

  defp check_mutation_success(response, field) do
    case get_in(response, ["data", field, "success"]) do
      false -> {:error, {:linear_mutation_failed, field, response}}
      _ -> {:ok, response}
    end
  end

  defp fetch_path(body, path, default_or_error) do
    case get_in(body, path) do
      nil when is_list(default_or_error) -> {:ok, default_or_error}
      nil -> {:error, default_or_error}
      value -> {:ok, value}
    end
  end
end
