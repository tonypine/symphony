defmodule SymphonyElixir.Linear.IssueNormalizer do
  @moduledoc """
  Turns Linear's view of an issue into Symphony's `Linear.Issue`, from either source: a GraphQL node
  the poll fetched (`from_graphql_node/2`) or the `data` of a webhook delivery
  (`from_webhook_data/1`). Both read the same fields the same way, so the same ticket gives the same
  `Issue` from either.

  A delivery carries less than the poll query: no children, no comments and no project slug. A field the delivery doesn't carry is `:unknown` (the project's slug is
  left out of its map), never empty, so a later merge can tell "Linear said none" from "this source
  didn't say" and never erases a known fact with a missing one. A value of the wrong shape in a
  delivery reads as nothing, never a raise.
  """

  alias SymphonyElixir.{AgentLabels, Connected, IssueSummary, Linear.Issue}

  @comment_limit 3
  @comment_body_limit 800
  @workpad_markers AgentLabels.known_workpad_markers()

  @typedoc "Whose issues the worker takes: nil for anyone's, else the assignee ids it matches."
  @type assignee_filter :: %{required(:match_values) => MapSet.t(String.t()), optional(atom()) => term()} | nil

  @typedoc "A comment as an `Issue` holds it, with its Linear id when the source gives one."
  @type comment :: %{
          optional(:id) => String.t(),
          author: String.t(),
          body: String.t(),
          created_at: DateTime.t() | nil
        }

  @created_issue_fields """
  id
        identifier
        title
        description
        priority
        state { name }
        team { key name }
        project { id name slugId }
        branchName
        url
        assignee { id }
        labels { nodes { name } }
        createdAt
        updatedAt
  """

  @doc """
  The fields an `issueCreate` asks of the issue it creates: the ones `from_graphql_node/2` reads,
  so the new ticket's record is built from the create's answer and never read back. A new issue has
  no children and no comments, so they are not asked.
  """
  @spec created_issue_fields() :: String.t()
  def created_issue_fields, do: String.trim(@created_issue_fields)

  @doc """
  The `Issue` for a GraphQL issue node, or nil for anything else. Its `parent` is the issue the node
  says it is a sub-issue of (identifier and title), nil when it has none: the read that files a
  ticket puts it on the ticket's record, the one place that says which ticket it is under. `assigned_to_worker` is true
  without an `assignee_filter`, else whether the node's assignee is one it matches; candidate queries
  filter by assignee server-side, so the by-id refresh is where it matters.
  """
  @spec from_graphql_node(term(), assignee_filter()) :: Issue.t() | nil
  def from_graphql_node(issue, assignee_filter) when is_map(issue) do
    assignee = issue["assignee"]

    %Issue{
      id: issue["id"],
      identifier: issue["identifier"],
      title: issue["title"],
      # Symphony's own summary block is not part of the ticket's requirements.
      description: IssueSummary.strip(issue["description"]),
      priority: parse_priority(issue["priority"]),
      state: name_of(issue["state"]),
      team: extract_team(issue),
      project: extract_project(issue),
      branch_name: issue["branchName"],
      url: issue["url"],
      assignee_id: assignee_field(assignee, "id"),
      sub_issues: extract_sub_issues(issue),
      # The ticket it is a sub-ticket of: what its record keeps (`SymphonyElixir.TicketState`).
      parent: Connected.parent(issue["parent"]),
      labels: extract_labels(issue),
      comments: comments(issue),
      assigned_to_worker: assigned_to_worker?(assignee, assignee_filter),
      created_at: parse_datetime(issue["createdAt"]),
      updated_at: parse_datetime(issue["updatedAt"])
    }
  end

  def from_graphql_node(_issue, _assignee_filter), do: nil

  @doc """
  The `Issue` for the `data` of a Linear `Issue` webhook delivery, or nil for anything else. Linear
  sends it in its REST-like shape: `labels` a list, not a connection. Children, comments (and the
  rulings and linked issues read from them) are never in a delivery, so they are `:unknown`, as is
  `branch_name` when the delivery lacks it. Linear's blocker links are not read, from a delivery or a
  node: a ticket's dependencies are Symphony's own (`SymphonyElixir.TicketState`'s `depends_on`). A delivery's project has no slug, so
  its map has no `:slug_id` unless the delivery gives one; it keeps the project's `:url`, which ends
  in the slug (`SymphonyElixir.Routing.PollScope` routes a new ticket by it) and which a record
  drops. `assigned_to_worker` keeps its default: the assignee filter is the poll's, and the record
  applies it.
  """
  @spec from_webhook_data(term()) :: Issue.t() | nil
  def from_webhook_data(data) when is_map(data) do
    %Issue{
      id: data["id"],
      identifier: data["identifier"],
      title: data["title"],
      description: IssueSummary.strip(data["description"]),
      priority: parse_priority(data["priority"]),
      state: name_of(data["state"]),
      team: extract_team(data),
      project: webhook_project(data),
      branch_name: Map.get(data, "branchName", :unknown),
      url: data["url"],
      assignee_id: assignee_field(data["assignee"], "id"),
      sub_issues: :unknown,
      labels: extract_labels(data),
      comments: :unknown,
      rulings: :unknown,
      linked_issues: :unknown,
      created_at: parse_datetime(data["createdAt"]),
      updated_at: parse_datetime(data["updatedAt"])
    }
  end

  def from_webhook_data(_data), do: nil

  @doc """
  The comments an `Issue` keeps from a node's `comments` connection: the workpad, if any, then the
  newest others, three in all, each body cut to 800 characters. Empty bodies are skipped.
  """
  @spec comments(map()) :: [comment()]
  def comments(%{"comments" => %{"nodes" => comments}}) when is_list(comments) do
    normalized_comments =
      comments
      |> Enum.with_index()
      |> Enum.flat_map(fn {comment, index} ->
        case normalize_comment(comment, index) do
          nil -> []
          normalized -> [normalized]
        end
      end)
      |> Enum.reverse()

    workpad_comment = Enum.find(normalized_comments, & &1.contains_workpad_marker)

    normalized_comments
    |> select_comments(workpad_comment)
    |> Enum.map(&Map.take(&1, [:author, :body, :created_at]))
  end

  def comments(_issue), do: []

  defp assignee_field(%{} = assignee, field) when is_binary(field), do: assignee[field]
  defp assignee_field(_assignee, _field), do: nil

  defp extract_team(%{"team" => %{} = team}) do
    %{
      key: team["key"],
      name: team["name"]
    }
  end

  defp extract_team(_issue), do: nil

  defp extract_project(%{"project" => %{} = project}) do
    %{
      id: project["id"],
      name: project["name"],
      slug_id: project["slugId"]
    }
  end

  defp extract_project(_issue), do: nil

  # A delivery's project has no `slugId`: the key is left out rather than nil, so the poll's slug
  # (which routes match on) survives a merge.
  defp webhook_project(%{"project" => %{} = project} = data) do
    extracted = if Map.has_key?(project, "slugId"), do: extract_project(data), else: Map.delete(extract_project(data), :slug_id)
    if is_binary(project["url"]), do: Map.put(extracted, :url, project["url"]), else: extracted
  end

  defp webhook_project(_data), do: nil

  # The `name` of a nested entity (a state), or nil when it isn't an entity with a string name.
  defp name_of(%{"name" => name}) when is_binary(name), do: name
  defp name_of(_entity), do: nil

  defp assigned_to_worker?(_assignee, nil), do: true

  defp assigned_to_worker?(%{} = assignee, %{match_values: match_values})
       when is_struct(match_values, MapSet) do
    case trimmed(assignee["id"]) do
      nil -> false
      assignee_id -> MapSet.member?(match_values, assignee_id)
    end
  end

  defp assigned_to_worker?(_assignee, _assignee_filter), do: false

  defp trimmed(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trimmed(_value), do: nil

  # A GraphQL connection (`%{"nodes" => [...]}`) or a delivery's plain list.
  defp nodes(%{"nodes" => nodes}) when is_list(nodes), do: nodes
  defp nodes(nodes) when is_list(nodes), do: nodes
  defp nodes(_connection), do: []

  defp extract_labels(issue) do
    issue["labels"]
    |> nodes()
    |> Enum.flat_map(fn
      %{"name" => name} when is_binary(name) -> [String.downcase(name)]
      _label -> []
    end)
  end

  defp extract_sub_issues(%{"children" => %{"nodes" => children}}) when is_list(children) do
    Enum.flat_map(children, fn
      %{} = child -> [%{id: child["id"], identifier: child["identifier"], state: name_of(child["state"])}]
      _child -> []
    end)
  end

  defp extract_sub_issues(_), do: []

  defp normalize_comment(%{"body" => body} = comment, index) when is_binary(body) do
    trimmed_body = String.trim(body)

    if trimmed_body == "" do
      nil
    else
      %{
        index: index,
        author: comment_author(comment),
        body: truncate_comment_body(body),
        contains_workpad_marker: Enum.any?(@workpad_markers, &String.contains?(body, &1)),
        created_at: parse_datetime(comment["createdAt"])
      }
    end
  end

  defp normalize_comment(_comment, _index), do: nil

  defp comment_author(%{"user" => %{"name" => name}}) when is_binary(name) do
    case String.trim(name) do
      "" -> "Unknown"
      author -> author
    end
  end

  defp comment_author(_comment), do: "Unknown"

  defp truncate_comment_body(body) when is_binary(body) do
    String.slice(body, 0, @comment_body_limit)
  end

  defp select_comments(comments, nil) do
    Enum.take(comments, @comment_limit)
  end

  defp select_comments(comments, workpad_comment) when is_map(workpad_comment) do
    recent_comments =
      comments
      |> Enum.reject(&(&1.index == workpad_comment.index))
      |> Enum.take(@comment_limit - 1)

    [workpad_comment | recent_comments]
  end

  defp parse_datetime(raw) when is_binary(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp parse_datetime(_raw), do: nil

  defp parse_priority(priority) when is_integer(priority), do: priority
  defp parse_priority(_priority), do: nil
end
