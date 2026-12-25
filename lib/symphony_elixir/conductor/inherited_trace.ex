defmodule SymphonyElixir.Conductor.InheritedTrace do
  @moduledoc """
  What the first trace of a split ticket's sub-ticket takes as read: the segments of the parent's
  newest trace that the sub-ticket owns, with their evidence, so its reviewer traces what the
  sub-ticket's own plan adds or changes (`parent_segments` of its facts).

  Each says whether it is to be `read_again`. The parent's trace holds the `commit` it read the code
  at, and each segment the `files` its evidence rests on (`SymphonyElixir.TraceRecord`). A segment
  with no gap stands when the code is still at that commit, or when it names its files and none of them is
  among the paths git lists as changed from that commit to the one the sub-ticket's workspace is at. Any other
  is read again: one that names no files, and every one when git cannot compare the two (another repository, an older trace that holds no commit).
  """

  require Logger

  alias SymphonyElixir.Conductor.Facts
  alias SymphonyElixir.{TicketState, Workspace}

  @shown ~w(id name where exists evidence files)

  @doc """
  The parent's segments the ticket `record` owns, with string keys, for a reviewer that reads the code in
  `workspace` (nil for none); empty for a ticket no traced split made.
  """
  @spec segments(map(), Path.t() | nil) :: [map()]
  def segments(record, workspace) do
    record = TicketState.normalize(record)

    case Facts.inherited(record) do
      nil ->
        []

      %{segments: segments, flagged: flagged} = trace ->
        changed = if trace.repo_key == record.repo_key, do: changed_paths(trace.commit, workspace, record), else: :unknown

        for segment <- segments, do: shown(segment, flagged, changed)
    end
  end

  defp shown(segment, flagged, changed) do
    segment = Map.new(segment, fn {name, value} -> {to_string(name), value} end)
    segment |> Map.take(@shown) |> Map.put("read_again", segment["id"] in flagged or not stands?(segment, changed))
  end

  # Who makes a segment and what tests it is not said: the parent's plan named a sub-ticket there, and
  # this ticket's own plan names a check.
  defp stands?(_segment, :same), do: true
  defp stands?(_segment, :unknown), do: false
  defp stands?(%{"files" => [_ | _] = files}, changed), do: not Enum.any?(files, fn file -> Enum.any?(changed, &under?(&1, file)) end)
  defp stands?(_segment, _changed), do: false

  # A segment may rest on a folder: what it says is not there would be a new file of it.
  defp under?(path, file), do: path == file or String.starts_with?(path, String.trim_trailing(file, "/") <> "/")

  defp changed_paths(commit, workspace, record) when is_binary(commit) and is_binary(workspace) do
    if commit(workspace) == commit do
      :same
    else
      case Workspace.safe_git_stdout(["-C", workspace, "diff", "--name-only", "--no-renames", "-z", commit, "HEAD", "--"]) do
        {paths, 0, _stderr} ->
          String.split(paths, <<0>>, trim: true)

        {_output, status, stderr} ->
          Logger.warning(
            "A sub-ticket's reviewer reads all its parent's segments again issue_id=#{record.issue_id} issue_identifier=#{record.issue_identifier} " <>
              "commit=#{commit}: git could not compare it with the workspace (exit #{status}: #{String.trim(stderr)})"
          )

          :unknown
      end
    end
  end

  defp changed_paths(_commit, _workspace, _record), do: :unknown

  @doc "The commit the checkout in `workspace` is at; nil when there is none."
  @spec commit(Path.t() | nil) :: String.t() | nil
  def commit(nil), do: nil

  def commit(workspace) do
    case Workspace.safe_git_stdout(["-C", workspace, "rev-parse", "--verify", "HEAD"]) do
      {commit, 0, _stderr} -> String.trim(commit)
      _no_checkout -> nil
    end
  end
end
