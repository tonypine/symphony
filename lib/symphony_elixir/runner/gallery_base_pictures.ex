defmodule SymphonyElixir.Runner.GalleryBasePictures do
  @moduledoc """
  The pictures of a base's Gallery, drawn once and read by every later QA pass that would draw the same
  (`SymphonyElixir.Runner.QaStepDriver`): by a pass that had that base, or by the pass of the change that became it, whose
  own pictures are kept under its commit's tree, as a base's are. Symphony keeps them (`SymphonyElixir.RemoteRuns.GalleryBasePictures`), since a
  pass runs in its ticket's own sandbox, on any host, and what that sandbox holds goes with it.

  They follow the base's git tree, as builds do (`SymphonyElixir.Runner.BuildStore`), and all else they are drawn from.
  The key (`key/3`) is made of:

    * what the driver asks for: the base's tree (its sources, its manifest and so its gallery's command, its lockfiles),
      the part, the one width they are drawn at, in px, and each appearance, in their order, since the pictures
      are named by them, and, when the gallery needs the app running, what the app is started with. A pass that draws at
      several widths has a key, and keeps a set, for each, so another that draws at some of them reads those;
    * what draws: the UI adapters by their trees (the browser's version, the pixel density and how a page is pictured are
      theirs), the runner's tree, and the version installed of each runtime the base declares;
    * where it is drawn: the run image (its fonts and libraries) and the processor's architecture for a web part; for any
      other part, and on a host with no run image, also the host, whose screen, devices and system draw it, and on
      macOS the versions of the system and of Xcode;
    * what reaches it from outside: the run's internet access and allowed hosts, the images of its services, the values of its secrets;
    * the day, by the sandbox's clock: a story that shows how long ago something was is another picture tomorrow.

  When a version can't be told there is no key: the pictures are drawn, and not kept.

  The secrets' values are read from the runner's own environment, where the run already holds them, and go with every
  other fact into the one SHA-256 that is the key. They are in no other hash, and neither they nor the facts are sent,
  written, logged or part of an answer: what leaves `key/3` is the key, or a sentence that names a version command. The
  day, the tree and the rest being in the same hash, two keys tell nothing of which fact differs.

  A set holds the pictures a pass drew and, in a file beside them, what that gallery lists with what each entry is
  drawn from. A pass draws only the entries its change can have changed, so a set may lack the others.

  Symphony keeps each picture once, by the SHA-256 of its bytes, and a set as the list of its pictures' names and SHA-256s. Of a Gallery of
  hundreds a change changes a few, so only the pictures Symphony does not have are sent, and only those the pass does not
  hold are read (`held`, the pictures it drew itself), each in a request of its own, `@at_once` at once.
  """

  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.Runner.{Mcp, Prepare, QaSteps, RunApiClient}
  alias SymphonyElixir.Workspace

  # Changed when what is kept, or how a picture is named, does.
  @key_version 3
  @question_timeout_ms 60_000
  # What a picture waits for is mostly the way to Symphony and back.
  @at_once 8

  @typedoc "Pictures by their file names."
  @type pictures :: %{String.t() => binary()}

  @typedoc """
  What the driver asks the store: the `key` of the pictures its own facts and the base's manifest make, `fetch` and
  `keep` by that key, each answering why not in words that go inside a sentence. `fetch` is given the bytes of the
  pictures the pass holds, which it does not read again, and which of the set's names it asks for (`wanted?`).
  """
  @type store :: %{
          key: (map(), RepoManifest.t() -> {:ok, String.t()} | {:error, String.t()}),
          fetch: (String.t(), [binary()], (String.t() -> boolean()) -> {:ok, pictures()} | {:error, String.t()}),
          keep: (String.t(), pictures() -> :ok | {:error, String.t()})
        }

  @doc "The store of the pass of the walk's `context`; nil for one with no Symphony to ask."
  @spec store(map()) :: store() | nil
  def store(%{run_api: run_api} = context), do: %{key: &key(context, &1, &2), fetch: &fetch(&1, &2, &3, run_api), keep: &keep(&1, &2, run_api)}

  def store(_context), do: nil

  @doc "The key of the pictures the driver would draw by `drawing` (its own facts) of the base whose manifest is `manifest`, or why there is none."
  @spec key(map(), map(), RepoManifest.t()) :: {:ok, String.t()} | {:error, String.t()}
  def key(%{spec: spec} = context, drawing, %RepoManifest{} = manifest) do
    read_secret = Mcp.secret_reader(spec)
    platform = platform(spec, manifest, drawing[:product])

    facts = %{
      version: @key_version,
      drawing: drawing,
      platform: platform,
      adapters: spec["adapters"],
      runner_tree: spec["runner_tree"],
      image: spec["image"],
      architecture: to_string(:erlang.system_info(:system_architecture)),
      host: if(platform != :web or is_nil(spec["image"]), do: spec["host_id"]),
      internet: {spec["internet_access"], spec["egress"]},
      service_images: {spec["app_service_images"], Enum.map(spec["services"] || [], & &1["image"])},
      secrets: spec["manifest"] |> RepoManifest.secret_names() |> Map.new(&{&1, read_secret.(&1)}),
      day: Map.get_lazy(context, :today, fn -> NaiveDateTime.to_date(NaiveDateTime.local_now()) end)
    }

    with {:ok, versions} <- installed_versions(context, manifest) do
      # `:deterministic` writes a map in one order, so equal facts are equal bytes.
      facts = :erlang.term_to_binary(Map.put(facts, :versions, versions), [:deterministic])
      {:ok, :sha256 |> :crypto.hash(facts) |> Base.encode16(case: :lower)}
    end
  end

  # What each question about an installed version answers. `node 22` names no version: the
  # name of the folder it is installed in does (its path may hold the sandbox user's own home).
  defp installed_versions(%{host: host} = context, manifest) do
    runtimes = manifest |> RepoManifest.for_platform(host) |> Map.fetch!(:toolchains) |> List.first() |> Prepare.runtimes_of()
    questions = for({tool, version} <- Enum.sort(runtimes), do: "mise where '#{tool}@#{version}' 2>/dev/null") ++ system_questions(host)
    run = Map.get(context, :version_command, &Workspace.run_step_command/5)

    Enum.reduce_while(questions, {:ok, []}, fn question, {:ok, versions} ->
      case run.(question, context.workspace, nil, %{}, @question_timeout_ms) do
        {:ok, {printed, 0}} -> {:cont, {:ok, [{question, printed |> String.trim() |> Path.basename()} | versions]}}
        _unanswered -> {:halt, {:error, "`#{question}` told no version"}}
      end
    end)
  end

  defp system_questions(:macos), do: ["sw_vers; xcodebuild -version 2>/dev/null || true"]
  defp system_questions(_in_the_run_image), do: []

  defp platform(spec, manifest, part) do
    driven = manifest |> QaSteps.drive_on_pass_platforms(QaSteps.passes(spec)) |> QaSteps.driven_product(part)
    driven && driven.platform
  end

  defp fetch(key, held, wanted?, run_api) do
    held = Map.new(held, &{digest(&1), &1})

    with {:ok, set} <- RunApiClient.get_gallery_set(key, run_api),
         set = Map.filter(set, fn {name, _sha256} -> wanted?.(name) end),
         to_read = set |> Map.values() |> Enum.uniq() |> Enum.reject(&is_map_key(held, &1)),
         {:ok, read} <- at_once(to_read, &RunApiClient.get_gallery_picture(&1, run_api)) do
      pictures = Map.merge(held, read)
      {:ok, Map.new(set, fn {name, sha256} -> {name, Map.fetch!(pictures, sha256)} end)}
    else
      {:error, {:status, 404, _body}} -> {:error, "none are kept drawn the same way today"}
      {:error, {:status, 410, _body}} -> {:error, "the ones kept were damaged, and are removed"}
      {:error, reason} -> {:error, "the ones kept could not be read: #{FailureCause.describe(reason)}"}
    end
  end

  defp keep(key, pictures, run_api) do
    set = Map.new(pictures, fn {name, bytes} -> {name, digest(bytes)} end)
    bytes_of = Map.new(pictures, fn {name, bytes} -> {set[name], bytes} end)

    with {:ok, [_one | _more] = missing} <- RunApiClient.keep_gallery_set(key, set, run_api),
         {:ok, _sent} <- at_once(missing, &RunApiClient.put_gallery_picture(&1, bytes_of[&1], run_api)),
         {:ok, [_one | _more] = missing} <- RunApiClient.keep_gallery_set(key, set, run_api) do
      {:error, "Symphony still lacks #{length(missing)} of them once they were sent"}
    else
      {:ok, []} -> :ok
      {:error, reason} -> {:error, FailureCause.describe(reason)}
    end
  end

  # The answer to `work` of each of `sha256s`, or the first failure.
  defp at_once(sha256s, work) do
    sha256s
    |> Task.async_stream(&{&1, work.(&1)}, max_concurrency: @at_once, timeout: :infinity, ordered: false)
    |> Enum.reduce_while({:ok, %{}}, fn
      {:ok, {sha256, {:ok, answer}}}, {:ok, answers} -> {:cont, {:ok, Map.put(answers, sha256, answer)}}
      {:ok, {_sha256, {:error, _reason} = error}}, _answers -> {:halt, error}
    end)
  end

  defp digest(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
end
