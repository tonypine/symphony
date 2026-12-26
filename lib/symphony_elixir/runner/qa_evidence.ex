defmodule SymphonyElixir.Runner.QaEvidence do
  @moduledoc """
  The one folder a QA pass writes in: the pictures and reports of the `ui_*` tools, the Gallery
  pictures to judge, what its agents write and the files the app is given to open. It stands beside
  the ticket's clone, never in it, so nothing of a pass is the ticket's work
  (`SymphonyElixir.Runner.Prepare.beside_workspace/2`). Its place is the sandbox user's home, not `$TMPDIR`: on a macOS host the app
  runs as the desktop user, which reaches the sandbox's home while the pass has the desktop and
  never its temp folder.

  It is named after the ticket, so a pass that goes on after a lost runner finds its files there; a
  new pass starts with it empty (`clear/1`). The prompts name it `{{evidence_folder}}`
  (`fill_prompt/2`). The ticket names each file by its path in the folder (`path_in/2`), as the
  `ui_*` tools answer theirs.
  """

  require Logger

  alias SymphonyElixir.Runner.Prepare

  @marker "{{evidence_folder}}"
  @marker_name "evidence_folder"

  @doc "The evidence folder of `issue_id`'s pass in the clone `workspace`."
  @spec folder(Path.t(), String.t() | nil) :: Path.t()
  def folder(workspace, issue_id), do: Prepare.beside_workspace(workspace, "qa-evidence-#{issue_id}")

  @doc """
  The folder a coding run's `ui_*` tools write in, in the clone `workspace` of `issue_id`: its own,
  never the QA pass's, whose folder beside it keeps the logs of the commits' builds.
  """
  @spec coding_folder(Path.t(), String.t() | nil) :: Path.t()
  def coding_folder(workspace, issue_id), do: Prepare.beside_workspace(workspace, "coding-evidence-#{issue_id}")

  @doc "The marker a prompt names the folder with, as `SymphonyElixir.QaAgent.PromptTerms` keeps it."
  @spec marker_name() :: String.t()
  def marker_name, do: @marker_name

  @doc "`text`, or every text of a tool's spec, with the folder's marker filled."
  @spec fill_prompt(term(), Path.t()) :: term()
  def fill_prompt(text, folder) when is_binary(text), do: String.replace(text, @marker, folder)
  def fill_prompt(%{} = spec, folder), do: Map.new(spec, fn {key, value} -> {key, fill_prompt(value, folder)} end)
  def fill_prompt(list, folder) when is_list(list), do: Enum.map(list, &fill_prompt(&1, folder))
  def fill_prompt(value, _folder), do: value

  @doc """
  Where the pass's app environment writes what the apps print, beside the evidence `folder`: an app
  may print its secrets, so its log as it is stays out of the folder whose files go to the ticket, and
  goes when the pass's sessions are closed, whatever ended it (`remove_logs/1`).
  """
  @spec log_folder(Path.t()) :: Path.t()
  def log_folder(folder), do: folder <> "-app-logs"

  @doc "Empties the folder, for a pass that starts."
  @spec clear(Path.t()) :: :ok
  def clear(folder) do
    remove(folder)
    File.mkdir_p!(folder)
  end

  @doc "Removes the folder, once the pass ended and its files are on the ticket."
  @spec remove(Path.t()) :: :ok
  def remove(folder) do
    remove_folder(folder)
    remove_logs(folder)
  end

  @doc "Removes what the apps of the pass printed, once they are closed: a pass that goes on starts its own."
  @spec remove_logs(Path.t()) :: :ok
  def remove_logs(folder), do: folder |> log_folder() |> remove_folder()

  defp remove_folder(folder) do
    with {:error, reason, path} <- File.rm_rf(folder) do
      Logger.warning("The QA evidence folder #{folder} could not be removed: #{path}: #{:file.format_error(reason)}")
    end

    :ok
  end

  @doc """
  The path an evidence `entry` names. An agent may say after it what the file shows
  (`look-1.png (the open list)`), so it is the longest beginning of the entry that is a file `file?` knows,
  cut where a file's name can end; the entry, trimmed, when it begins with none.
  """
  @spec named_path(String.t(), (String.t() -> boolean())) :: String.t()
  def named_path(entry, file?) do
    entry = String.trim(entry)
    ends = for [{position, _length}] <- Regex.scan(~r/[^\w.\/-]/u, entry, return: :index), position > 0, do: binary_part(entry, 0, position)
    Enum.find([entry | Enum.reverse(ends)], entry, file?)
  end

  @doc "The path in the folder of the file `entry` names (`named_path/2`), an absolute path or one in the folder; `entry` trimmed when it names none."
  @spec path_in(Path.t(), String.t()) :: String.t()
  def path_in(folder, entry) do
    entry = named_path(entry, &file_in?(folder, &1))
    path = Path.expand(entry, folder)
    if String.starts_with?(path, folder <> "/") and (Path.type(entry) == :absolute or File.exists?(path)), do: Path.relative_to(path, folder), else: entry
  end

  defp file_in?(folder, entry) do
    path = Path.expand(entry, folder)
    String.starts_with?(path, folder <> "/") and File.regular?(path)
  end

  @doc "The paths in the folder of the files the evidence `entries` name, the ones that are not there included when an entry names them by the folder."
  @spec named_files(Path.t(), [term()]) :: [String.t()]
  def named_files(folder, entries) do
    for entry <- entries, is_binary(entry), path = path_in(folder, entry), path != String.trim(entry) or File.regular?(Path.join(folder, path)), uniq: true, do: path
  end

  @doc "A verdict's arguments with each `evidence` entry named as `name` names it."
  @spec name_evidence(term(), (String.t() -> String.t())) :: term()
  def name_evidence(%{} = map, name) do
    Map.new(map, fn
      {"evidence", entries} -> {"evidence", entries |> List.wrap() |> Enum.map(&if(is_binary(&1), do: name.(&1), else: &1))}
      {key, value} -> {key, name_evidence(value, name)}
    end)
  end

  def name_evidence(list, name) when is_list(list), do: Enum.map(list, &name_evidence(&1, name))
  def name_evidence(value, _name), do: value

  @doc "Every `evidence` entry in a verdict's arguments."
  @spec evidence_entries(term()) :: [term()]
  def evidence_entries(%{} = map) do
    Enum.flat_map(map, fn
      {"evidence", entries} -> List.wrap(entries)
      {_key, value} -> evidence_entries(value)
    end)
  end

  def evidence_entries(list) when is_list(list), do: Enum.flat_map(list, &evidence_entries/1)
  def evidence_entries(_value), do: []
end
