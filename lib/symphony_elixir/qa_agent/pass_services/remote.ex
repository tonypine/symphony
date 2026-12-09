defmodule SymphonyElixir.QaAgent.PassServices.Remote do
  @moduledoc """
  `SymphonyElixir.QaAgent.PassServices` in a host's sandbox (`SymphonyElixir.Runner.QaSteps`),
  which has none of Symphony's stores:

    * where the pass stands is kept in a file of the runner's (the context's `pass_file`), and the
      pass goes on from it when the run that kept it is the same run, restarted in its sandbox, or
      one Symphony's restart interrupted (`SymphonyElixir.PhaseSteps.RemoteSink.find_interrupted_run/2`);
    * the Gallery pictures are kept as the pass's evidence, as the `ui_*` tools keep theirs
      (`SymphonyElixir.PhaseSteps.RemoteSink.keep_ui_evidence/2`: one `QA picture` note each);
    * the text around each step's prompt was computed by Symphony at dispatch, from its record
      (`SymphonyElixir.RemoteRuns.SteppedQa`), and rides on the job: `prompt_parts` (each part of
      `SymphonyElixir.QaAgent.prompt_parts/3`, by name), `design_checks`; the steers and messages
      that came after dispatch reach the run as its steers do, not here;
    * the pages the app opens on are the `page` values its product declares as launch settings
      (`pages` on the job), and a setting's page opens there when it is one of them.
  """

  @behaviour SymphonyElixir.QaAgent.PassServices

  alias SymphonyElixir.PhaseSteps.RemoteSink

  @impl true
  def get_pass(context) do
    with {:ok, bytes} <- File.read(context.pass_file),
         %{} = pass <- :erlang.binary_to_term(bytes, [:safe]) do
      pass
    else
      _none -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @impl true
  def put_pass(context, pass) do
    with :ok <- File.mkdir_p(Path.dirname(context.pass_file)) do
      File.write(context.pass_file, :erlang.term_to_binary(pass))
    end
  end

  @impl true
  def delete_pass(context) do
    case File.rm(context.pass_file) do
      {:error, :enoent} -> :ok
      other -> other
    end
  end

  @impl true
  def restart_interrupted?(context, run_id) do
    run_id == context.run_id or RemoteSink.find_interrupted_run(context, run_id) != nil
  end

  @impl true
  def keep_pictures(context, files, _caption) do
    evidence = for file <- files, do: %{kind: :picture, label: file, path: Path.join(context.workspace, file)}
    {:ok, length(RemoteSink.keep_ui_evidence(context, evidence))}
  end

  @impl true
  def turn_prompt(_job, build), do: build.()

  @impl true
  def prompt_parts(job, _parent, parts) do
    texts = Map.get(job, :prompt_parts, %{})

    parts
    |> Enum.map_join("\n", &(texts |> Map.get(&1, "") |> String.trim()))
    |> String.trim()
  end

  @impl true
  def design_checks(job), do: Map.get(job, :design_checks, [])

  @impl true
  def pages_text(job) do
    case Map.get(job, :pages, []) do
      [] -> "- The pages the app opens on: none declared; the app opens on its first page."
      pages -> "- The pages the app opens on (its `page` launch setting): " <> Enum.map_join(pages, ", ", &"`#{&1}`")
    end
  end

  @impl true
  def page_start(job, page) when is_binary(page) do
    if page in Map.get(job, :pages, []), do: %{view: page}
  end

  def page_start(job, %{} = start) do
    view = value(start, :view)
    view = if is_binary(view) and page_start(job, view), do: view
    ticket = value(start, :ticket)

    case {view, ticket} do
      {nil, nil} -> nil
      {view, nil} -> %{view: view}
      {nil, ticket} -> %{ticket: ticket}
      {view, ticket} -> %{view: view, ticket: ticket}
    end
  end

  def page_start(_job, _page), do: nil

  @impl true
  def page_start_text(_job, %{ticket: ticket, view: view}), do: "#{ticket}'s page over #{view}"
  def page_start_text(_job, %{ticket: ticket}), do: "#{ticket}'s page"
  def page_start_text(_job, %{view: view}), do: view

  defp value(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
end
