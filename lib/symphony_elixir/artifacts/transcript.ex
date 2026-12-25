defmodule SymphonyElixir.Artifacts.Transcript do
  @moduledoc """
  Where an agent session's transcript sits, so `SymphonyElixir.Artifacts` can keep a copy of it.

  Claude Code writes a session's transcript to
  `~/.claude/projects/<the session's working directory>/<session id>.jsonl`, the folder named after
  the working directory with every character other than a letter or a digit as `-` (a long one cut,
  with a hash of the path: `session_path/3`). That folder is
  one of Symphony's sensitive paths (`SymphonyElixir.SensitivePath`), so a transcript is only ever
  a `.jsonl` file under it (`root/1`), and an ingest names it as its only root. Codex keeps no
  transcript Symphony reads.
  """

  require Logger

  @type runtime :: :claude | :codex

  @doc """
  The folder Claude Code keeps its sessions' transcripts in: `~/.claude/projects`, or the
  application's `:claude_projects_dir` when set.
  """
  @spec root(:claude) :: Path.t()
  def root(:claude) do
    Path.expand(Application.get_env(:symphony_elixir, :claude_projects_dir) || "~/.claude/projects")
  end

  @doc """
  The transcript of a session of `runtime` run in `cwd` with `session_id`: `reported_path`, the path
  the run reported, when it is a `.jsonl` file under `root/1` (any other is ignored and logged);
  otherwise, for a Claude Code session, its file under `root/1` when it exists. A Codex session and
  a session with no id or working directory have none.
  """
  @spec locate(runtime() | nil, Path.t() | nil, String.t() | nil, Path.t() | nil) :: {:ok, Path.t()} | :none
  def locate(:claude, cwd, session_id, reported_path) do
    case reported(reported_path) do
      {:ok, path} -> {:ok, path}
      :none -> derived(cwd, session_id)
    end
  end

  def locate(_runtime, _cwd, _session_id, _reported_path), do: :none

  @doc """
  The transcript of the Claude Code session `session_id` in whichever working directory's folder
  under `root/1` holds it, for a session run outside the working directory its run records (a QA
  pass runs in a worktree of its own). A session id is unique, so one file at most answers; none
  when no folder holds it, or the id would name a path outside its folder.
  """
  @spec find_session(runtime() | nil, String.t() | nil) :: {:ok, Path.t()} | :none
  def find_session(:claude, session_id) when is_binary(session_id) do
    if String.match?(session_id, ~r/\A[A-Za-z0-9_-]+\z/) do
      case Path.wildcard(Path.join([root(:claude), "*", session_id <> ".jsonl"])) do
        [path] -> {:ok, path}
        _none_or_ambiguous -> :none
      end
    else
      :none
    end
  end

  def find_session(_runtime, _session_id), do: :none

  defp reported(path) when is_binary(path) and path != "" do
    expanded = Path.expand(path)

    if transcript_file?(expanded) and String.starts_with?(expanded, root(:claude) <> "/") do
      {:ok, expanded}
    else
      Logger.warning("Ignoring the reported transcript path #{inspect(path)}: a transcript is a .jsonl file under #{root(:claude)}")
      :none
    end
  end

  defp reported(_path), do: :none

  @doc """
  A session file's `bytes` in parts of at most `max_bytes` each, cut between entries: one part, as it is, when it fits.
  An entry that is too large for a part by itself, or that is no text (a session cut off as it was written), is replaced by
  one that says its size and why; nothing else is left out.
  """
  @spec split(binary(), pos_integer()) :: [binary()]
  def split(bytes, max_bytes) do
    if byte_size(bytes) <= max_bytes and String.valid?(bytes), do: [bytes], else: split_entries(bytes, max_bytes)
  end

  defp split_entries(bytes, max_bytes) do
    bytes
    |> String.split("\n", trim: true)
    |> Enum.map(&fitting_entry(&1, max_bytes))
    |> Enum.chunk_while({[], 0}, &add_entry(&1, &2, max_bytes), &last_part/1)
  end

  defp last_part({entries, _size}), do: {:cont, joined(entries), {[], 0}}

  defp add_entry(entry, {entries, size}, max_bytes) do
    size_with = size + byte_size(entry) + 1

    if entries != [] and size_with > max_bytes,
      do: {:cont, joined(entries), {[entry], byte_size(entry) + 1}},
      else: {:cont, {[entry | entries], size_with}}
  end

  defp joined(entries), do: entries |> Enum.reverse() |> Enum.map_join(&(&1 <> "\n"))

  defp fitting_entry(entry, max_bytes) do
    cond do
      byte_size(entry) >= max_bytes -> left_out(entry, "Symphony keeps at most #{max_bytes} bytes of a session in one file")
      not String.valid?(entry) -> left_out(entry, "it is not text")
      true -> entry
    end
  end

  @doc "The entry that stands where `entry` was: how large that was, and `why` it is not there."
  @spec left_out(binary(), String.t()) :: String.t()
  def left_out(entry, why),
    do: Jason.encode!(%{type: "system", subtype: "entry_left_out", content: "An entry of #{byte_size(entry)} bytes is left out here: #{why}."})

  @doc "The label of part `number` of the `count` a session was split in: `label` itself when it is in one."
  @spec part_label(String.t(), pos_integer(), pos_integer()) :: String.t()
  def part_label(label, _number, 1), do: label
  def part_label(label, number, count), do: "#{label}, part #{number} of #{count}"

  @doc "Where Claude Code keeps the session file of `session_id` run in `cwd`, whether or not it is there."
  @spec session_path(:claude, Path.t(), String.t()) :: Path.t()
  def session_path(:claude, cwd, session_id), do: Path.join([root(:claude), project_folder(cwd), session_id <> ".jsonl"])

  defp derived(cwd, session_id) when is_binary(cwd) and cwd != "" and is_binary(session_id) do
    path = session_path(:claude, cwd, session_id)
    if String.match?(session_id, ~r/\A[A-Za-z0-9_-]+\z/) and File.regular?(path), do: {:ok, path}, else: :none
  end

  defp derived(_cwd, _session_id), do: :none

  # Claude Code's own rule, read from where it writes (SY-132): each UTF-16 unit other than a letter
  # or a digit becomes `-`, and a name past 200 units is cut there and ends in `-` and a hash of the
  # path (`31 * h + unit`, as a signed 32-bit integer, its absolute value in base 36).
  @project_folder_max 200

  defp project_folder(cwd) do
    units = for <<unit::16 <- :unicode.characters_to_binary(cwd, :utf8, :utf16)>>, do: unit
    name = units |> Enum.map(&if(alphanumeric?(&1), do: &1, else: ?-)) |> List.to_string()

    if length(units) <= @project_folder_max,
      do: name,
      else: String.slice(name, 0, @project_folder_max) <> "-" <> path_hash(units)
  end

  defp alphanumeric?(unit), do: unit in ?a..?z or unit in ?A..?Z or unit in ?0..?9

  defp path_hash(units) do
    hash = Enum.reduce(units, 0, fn unit, hash -> signed_32(hash * 31 + unit) end)
    hash |> abs() |> Integer.to_string(36) |> String.downcase()
  end

  defp signed_32(value) do
    <<signed::signed-32>> = <<value::32>>
    signed
  end

  defp transcript_file?(path), do: Path.extname(path) == ".jsonl"
end
