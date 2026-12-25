defmodule SymphonyElixir.AgentTools.CodeLookup do
  @moduledoc """
  The Conductor's look at the code: `code_search` finds lines that match a pattern and `code_read`
  reads lines of a file, or lists a folder. A Conductor turn runs in an empty folder with no file
  tool of its own (`SymphonyElixir.Conductor`), so these tools read the ticket's repository for it.

  They read git objects, never a file on disk: the repository's git source
  (`workspace.repo`, Symphony's own clone for a `workspace.source` repo) at one ref, the ticket's
  branch while its pull request is open, else the base branch (`origin/<base branch>`). So a lookup
  is read-only by construction, reads only what is committed, and works whether or not the ticket's
  workspace still exists. Every answer names the ref it read.

  A turn makes at most #{5} lookups. The record is the only source: each call that read the
  repository, whatever it found, records a `code.looked` on the ticket with the run's id, and the
  next call counts the ones of its run. A call refused before it read (a bad argument, no
  repository) records nothing. An answer is bounded: at most #{30} matching lines, at most #{150}
  lines read, each line cut at #{300} characters.
  """

  require Logger

  alias SymphonyElixir.AgentTools.FailureAnswer
  alias SymphonyElixir.AgentTools.TicketRepo
  alias SymphonyElixir.{Config, TicketEvents, TicketPullRequest, Workspace}

  @lookups_per_run 5
  @match_limit 30
  @line_limit 150
  @line_chars 300
  @pattern_chars 200
  @path_chars 500

  @type error :: {:code_lookup, %{String.t() => String.t()}}

  @doc "The tools' input schemas, as `SymphonyElixir.Codex.DynamicTool` lists them."
  @spec tool_specs() :: [map()]
  def tool_specs do
    [
      %{
        "name" => "code_search",
        "description" =>
          "Search the ticket's repository for lines matching a pattern (an extended regular expression), at the ticket's " <>
            "branch while its pull request is open, else the base branch. Returns at most #{@match_limit} matches as " <>
            "file, line and text. Counts as one of the #{@lookups_per_run} code lookups of this turn.",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["pattern"],
          "properties" => %{
            "pattern" => %{"type" => "string", "minLength" => 1, "maxLength" => @pattern_chars, "description" => "An extended regular expression."},
            "path" => %{"type" => "string", "maxLength" => @path_chars, "description" => "A folder or file to search in, relative to the repository root."}
          }
        }
      },
      %{
        "name" => "code_read",
        "description" =>
          "Read lines of a file of the ticket's repository, or list a folder's entries, at the ticket's branch while its " <>
            "pull request is open, else the base branch. Returns at most #{@line_limit} lines. Counts as one of the " <>
            "#{@lookups_per_run} code lookups of this turn.",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["path"],
          "properties" => %{
            "path" => %{"type" => "string", "maxLength" => @path_chars, "description" => "A file or folder, relative to the repository root; empty for the root."},
            "from_line" => %{"type" => "integer", "minimum" => 1, "description" => "The first line to read (default 1)."},
            "to_line" => %{"type" => "integer", "minimum" => 1, "description" => "The last line to read."}
          }
        }
      }
    ]
  end

  @doc "The arguments each tool takes, as `SymphonyElixir.Codex.DynamicTool` checks them."
  @spec tool_arguments() :: %{String.t() => [String.t()]}
  def tool_arguments, do: %{"code_search" => ["pattern", "path"], "code_read" => ["path", "from_line", "to_line"]}

  @doc "Runs `code_search` with `args` for the session `context` (see the moduledoc)."
  @spec search(map(), map()) :: {:ok, map()} | {:error, error()}
  def search(context, args) do
    with {:ok, pattern} <- pattern_argument(Map.get(args, "pattern")),
         {:ok, path} <- path_argument(Map.get(args, "path")),
         {:ok, source} <- source(context),
         {:ok, source} <- with_lookups_left(source) do
      {output, status} = git(source, ["grep", "-n", "-z", "-I", "-E", "-e", pattern, source.ref, "--" | List.wrap(path)])

      case status do
        status when status in [0, 1] ->
          matches = output |> lines() |> Enum.map(&match/1)
          event_id = record(source, context, %{tool: "code_search", pattern: pattern, path: path, found: length(matches)})
          {:ok, search_response(matches, source, event_id)}

        _status ->
          refusal("bad_pattern", "git could not search for this pattern: #{first_line(output)}")
      end
    end
  end

  @doc "Runs `code_read` with `args` for the session `context` (see the moduledoc)."
  @spec read(map(), map()) :: {:ok, map()} | {:error, error()}
  def read(context, args) do
    with {:ok, path} <- path_argument(Map.get(args, "path") || ""),
         {:ok, from, to} <- line_arguments(Map.get(args, "from_line"), Map.get(args, "to_line")),
         {:ok, source} <- source(context),
         {:ok, source} <- with_lookups_left(source) do
      object = "#{source.ref}:#{path || ""}"

      response =
        case git(source, ["cat-file", "-t", object]) do
          {"tree" <> _rest, 0} -> folder(source, object)
          {"blob" <> _rest, 0} -> file(source, object, from, to)
          _missing -> %{"found" => false, "message" => "No file or folder `#{path}` at #{source.ref}."}
        end

      found = Map.get(response, "entries", Map.get(response, "lines", [])) |> length()
      event_id = record(source, context, %{tool: "code_read", path: path || "", from_line: Map.get(response, "from_line"), to_line: Map.get(response, "to_line"), found: found})
      {:ok, response |> Map.merge(%{"ref" => source.ref, "lookups_left" => source.left - 1}) |> put_recorded(event_id)}
    end
  end

  defp folder(source, object) do
    {output, 0} = git(source, ["ls-tree", "--name-only", object])
    %{"kind" => "folder", "entries" => lines(output)}
  end

  defp file(source, object, from, to) do
    {content, 0} = git(source, ["cat-file", "blob", object])

    if String.contains?(content, <<0>>),
      do: %{"kind" => "file", "binary" => true, "lines" => [], "message" => "A binary file: nothing to read."},
      else: text_lines(content, from, to)
  end

  # Lines `from` to `to` of a text file, at most `@line_limit`, each numbered.
  defp text_lines(content, from, to) do
    all = content |> String.split("\n") |> drop_final_empty()
    total = length(all)
    last = Enum.min([to || total, from + @line_limit - 1, total])
    shown = if from > total, do: [], else: all |> Enum.slice((from - 1)..(last - 1)//1) |> Enum.with_index(from) |> Enum.map(&numbered/1)
    wanted = to || total

    %{"kind" => "file", "total_lines" => total, "lines" => shown}
    |> put_when(shown != [], "from_line", from)
    |> put_when(shown != [], "to_line", last)
    |> put_when(shown != [] and last < wanted, "more", "Lines #{last + 1} to #{wanted} are left: read them in another lookup.")
  end

  defp drop_final_empty(lines), do: if(List.last(lines) == "", do: Enum.drop(lines, -1), else: lines)
  defp numbered({line, number}), do: "#{number}: #{cut(line)}"

  # The repository's git source and the ref a lookup reads, for the run's ticket.
  defp source(context) do
    with {:ok, ticket} <- ticket(context),
         {:ok, dir} <- git_dir(ticket.repo_key),
         {:ok, ref} <- ref(ticket, dir) do
      {:ok, Map.merge(ticket, %{dir: dir, ref: ref, run_id: Map.get(context, :run_id), run_kind: Map.get(context, :run_kind)})}
    end
  end

  defp ticket(context) do
    case TicketRepo.ticket(context) do
      {:ok, ticket} -> {:ok, ticket}
      {:error, reason} -> refusal("no_repo", FailureAnswer.words({:ticket_repo, reason}))
    end
  end

  defp git_dir(repo_key) do
    with %{workspace: %{repo: repo}} when is_binary(repo) and repo != "" <- Config.settings_for_repo!(repo_key),
         dir = Path.expand(repo),
         true <- File.dir?(dir) do
      {:ok, dir}
    else
      _other -> refusal("no_repository", "Symphony has no git source of the repository `#{repo_key}` to read.")
    end
  end

  # The ticket's branch while its pull request is open (the local branch, else the fetched one),
  # else the base branch.
  defp ref(ticket, dir) do
    candidates = branch_refs(TicketPullRequest.get(ticket.repo_key, ticket.issue_id)) ++ ["origin/#{Config.base_branch(ticket.repo_key)}"]

    case Enum.find(candidates, &(git(%{dir: dir}, ["rev-parse", "--verify", "--quiet", "--end-of-options", "#{&1}^{commit}"]) |> elem(1) == 0)) do
      nil -> refusal("no_ref", "None of #{Enum.join(candidates, ", ")} is in Symphony's copy of the repository.")
      ref -> {:ok, ref}
    end
  end

  defp branch_refs(%{state: "open", branch: branch}) when is_binary(branch) and branch != "", do: [branch, "origin/#{branch}"]
  defp branch_refs(_record), do: []

  # The lookups the run has left before this one, counted from the `code.looked` it recorded.
  defp with_lookups_left(source) do
    case length(recorded(source)) do
      used when used >= @lookups_per_run ->
        refusal("limit_reached", "This turn already made its #{@lookups_per_run} code lookups. Answer from what you have, and say what you could not check.")

      used ->
        {:ok, Map.put(source, :left, @lookups_per_run - used)}
    end
  end

  defp recorded(%{issue_id: issue_id, run_id: run_id}) do
    events = with {:error, _reason} <- TicketEvents.query(issue_id, types: ["code.looked"], limit: :all), do: []
    Enum.filter(events, &(&1.run_id == run_id))
  end

  defp record(source, context, payload) do
    payload = payload |> Map.put(:ref, source.ref) |> Map.reject(fn {_key, value} -> is_nil(value) end)
    actor = {:agent, Map.get(context, :run_id), Map.get(context, :run_kind)}

    case TicketEvents.record(source.repo_key, source.issue_id, "code.looked", payload, actor: actor) do
      {:ok, event} ->
        event.id

      {:error, reason} ->
        Logger.warning("code lookup could not record code.looked issue_id=#{source.issue_id}: #{inspect(reason)}")
        nil
    end
  end

  defp search_response(matches, source, event_id) do
    %{"ref" => source.ref, "matches" => Enum.take(matches, @match_limit), "lookups_left" => source.left - 1}
    |> put_when(length(matches) > @match_limit, "more_matches", "and #{length(matches) - @match_limit} more: narrow the pattern or the path")
    |> put_recorded(event_id)
  end

  # `<ref>:<path>\0<line>\0<text>`, as `git grep -z` prints a match at a ref: a path may hold a `:`.
  defp match(line) do
    [ref_and_path, number, text] = String.split(line, <<0>>, parts: 3)
    [_ref, path] = String.split(ref_and_path, ":", parts: 2)
    %{"file" => path, "line" => String.to_integer(number), "text" => cut(text)}
  end

  defp pattern_argument(pattern) when is_binary(pattern) and pattern != "" and byte_size(pattern) <= @pattern_chars, do: {:ok, pattern}
  defp pattern_argument(_pattern), do: refusal("invalid_pattern", "`pattern` is a non-empty string of at most #{@pattern_chars} characters.")

  # A path relative to the repository root, with no `..` and no pathspec magic; nil or empty for the root.
  defp path_argument(nil), do: {:ok, nil}

  defp path_argument(path) when is_binary(path) and byte_size(path) <= @path_chars do
    path = path |> String.trim() |> String.trim_leading("./") |> String.trim_trailing("/")

    cond do
      path == "" -> {:ok, nil}
      String.starts_with?(path, ["/", ":", "-"]) or ".." in Path.split(path) -> refusal("invalid_path", "`path` is relative to the repository root, with no `..`.")
      true -> {:ok, path}
    end
  end

  defp path_argument(_path), do: refusal("invalid_path", "`path` is a string of at most #{@path_chars} characters.")

  defp line_arguments(from, to) do
    from = from || 1

    cond do
      not (is_integer(from) and from >= 1) -> refusal("invalid_lines", "`from_line` is a whole number from 1.")
      not (is_nil(to) or (is_integer(to) and to >= from)) -> refusal("invalid_lines", "`to_line` is a whole number no smaller than `from_line`.")
      true -> {:ok, from, to}
    end
  end

  # git's output, or its error when it failed (status 1 is `git grep` finding nothing).
  defp git(%{dir: dir}, args) do
    {output, status, stderr} = Workspace.safe_git_stdout(["-C", dir | args])
    {if(status in [0, 1], do: output, else: stderr), status}
  end

  defp lines(output), do: String.split(output, "\n", trim: true)
  defp first_line(output), do: output |> lines() |> List.first() || "no detail"
  defp cut(line), do: if(String.length(line) > @line_chars, do: String.slice(line, 0, @line_chars) <> "…", else: line)

  defp put_recorded(response, nil), do: response
  defp put_recorded(response, event_id), do: Map.put(response, "recorded", event_id)

  defp put_when(map, true, key, value), do: Map.put(map, key, value)
  defp put_when(map, false, _key, _value), do: map

  defp refusal(reason, message), do: {:error, {:code_lookup, %{"reason" => reason, "message" => message}}}
end
