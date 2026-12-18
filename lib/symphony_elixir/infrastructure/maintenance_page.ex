defmodule SymphonyElixir.Infrastructure.MaintenancePage do
  @moduledoc """
  The maintenance page a move's hold shows on the old host (`SymphonyElixir.Infrastructure.EnvironmentMove`): the
  site's own, which its manifest declares (`deploy.maintenance`: `SymphonyElixir.RepoManifest.Deploy`), or
  Symphony's generic one.

  `read/2` reads it once, as the move starts, from Symphony's clone at the commit of the version that is live, and the
  move keeps what it read: what the page is never changes while the site is held, whatever is pushed or whenever
  Symphony restarts. Only what the commit's tree holds is read, by its objects, never a file on disk: the page must be
  a plain file of at most #{div(64 * 1024, 1024)} KiB of UTF-8 text, and its folder of plain files, at most 100 of them
  and 1 MiB in all. A link or a submodule is refused, so nothing outside the repository is ever read. Anything that
  can't be read gives the generic page, with why.
  """

  alias SymphonyElixir.{RepoManifest, Workspace}

  @page_bytes 64 * 1024
  @assets_bytes 1024 * 1024
  @most_assets 100
  # A plain file in git's tree, executable or not; a link is 120000, a submodule 160000.
  @file_modes ~w(100644 100755)

  @typedoc """
  What a move shows: the site's own (`source` `repository`, its `page` path, its `html` and its `assets`, each file's
  path inside the folder with its content in base64) or the generic one (`source` `generic`, and `why`).
  """
  @type t :: %{String.t() => term()}

  @doc "The maintenance page of the version at `commit` in the clone `clone` (see the moduledoc)."
  @spec read(String.t(), String.t()) :: t()
  def read(clone, commit) when is_binary(clone) and is_binary(commit) do
    with {:ok, %{page: page, assets: assets}} <- declared(clone, commit),
         {:ok, html} <- page(clone, commit, page),
         {:ok, files} <- assets(clone, commit, assets) do
      %{"source" => "repository", "page" => page, "html" => html, "assets" => files}
    else
      {:error, why} -> generic(why)
    end
  end

  @doc "The generic page, and why it is the one shown."
  @spec generic(String.t()) :: t()
  def generic(why) when is_binary(why), do: %{"source" => "generic", "why" => why}

  defp declared(clone, commit) do
    case RepoManifest.read(clone, commit) do
      {:ok, %{deploy: %{maintenance: %{} = maintenance}}} -> {:ok, maintenance}
      {:ok, _manifest} -> {:error, "the site's manifest declares none at #{short(commit)}"}
      {:error, :no_manifest} -> {:error, "the site has no .symphony/manifest.yml at #{short(commit)}"}
      {:error, {_kind, detail}} -> {:error, "the site's manifest at #{short(commit)} is refused: #{detail |> List.wrap() |> Enum.join("; ")}"}
    end
  end

  defp page(clone, commit, path) do
    with {:ok, [entry]} <- entries(clone, commit, ["-l", commit, "--", path], path),
         :ok <- plain(entry),
         :ok <- at_most(entry.size, @page_bytes, "#{path} is larger than 64 KiB"),
         {:ok, html} <- blob(clone, entry) do
      if String.valid?(html), do: {:ok, html}, else: {:error, "#{path} is not UTF-8 text"}
    end
  end

  defp assets(_clone, _commit, nil), do: {:ok, %{}}

  defp assets(clone, commit, folder) do
    folder = String.trim_trailing(folder, "/")

    with {:ok, entries} <- entries(clone, commit, ["-r", "-l", commit, "--", folder <> "/"], folder),
         :ok <- at_most(length(entries), @most_assets, "#{folder} holds more than #{@most_assets} files"),
         :ok <- Enum.find_value(entries, :ok, &(with :ok <- plain(&1), do: nil)),
         :ok <- at_most(entries |> Enum.map(& &1.size) |> Enum.sum(), @assets_bytes, "#{folder} holds more than 1 MiB") do
      Enum.reduce_while(entries, {:ok, %{}}, fn entry, {:ok, files} ->
        case blob(clone, entry) do
          {:ok, content} -> {:cont, {:ok, Map.put(files, String.replace_prefix(entry.path, folder <> "/", ""), Base.encode64(content))}}
          refused -> {:halt, refused}
        end
      end)
    end
  end

  # The tree's entries at `arguments` (`git ls-tree`), none being an error that names `path`.
  defp entries(clone, commit, arguments, path) do
    case Workspace.safe_git(["-C", clone, "ls-tree", "-z" | arguments]) do
      {"", 0} -> {:error, "#{path} is not in #{short(commit)}"}
      {listed, 0} -> {:ok, for(line <- String.split(listed, <<0>>, trim: true), do: entry(line))}
      {said, _status} -> {:error, "git could not list #{path} at #{short(commit)}: #{String.trim(said)}"}
    end
  end

  defp entry(line) do
    [about, path] = String.split(line, "\t", parts: 2)
    [mode, _type, object, size] = String.split(about, " ", trim: true)
    %{mode: mode, object: object, size: size(Integer.parse(size)), path: path}
  end

  # A size git does not know (`-`, `BAD`) is of something that is no file, or whose object is lost.
  defp size({size, ""}), do: size
  defp size(_unknown), do: nil

  defp plain(%{mode: mode, size: size}) when mode in @file_modes and is_integer(size), do: :ok
  defp plain(%{mode: mode, path: path}) when mode in @file_modes, do: {:error, "git could not read #{path}"}
  defp plain(%{mode: "120000", path: path}), do: {:error, "#{path} is a link"}
  defp plain(%{path: path}), do: {:error, "#{path} is not a file"}

  defp at_most(value, most, _why) when value <= most, do: :ok
  defp at_most(_value, _most, why), do: {:error, why}

  defp blob(clone, %{object: object, path: path}) do
    case Workspace.safe_git(["-C", clone, "cat-file", "blob", object]) do
      {content, 0} -> {:ok, content}
      {said, _status} -> {:error, "git could not read #{path}: #{String.trim(said)}"}
    end
  end

  defp short(commit), do: String.slice(commit, 0, 7)
end
