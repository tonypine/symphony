defmodule SymphonyElixir.QaAgent.Design do
  @moduledoc """
  The design files a QA pass judges a UI against: the HTML screens and images attached to the
  ticket and to its parent, as Symphony kept them on each ticket's record when it filed it
  (`SymphonyElixir.DesignAttachments`). A plan run attaches its `screens.html` to the parent, so a
  QA pass on a sub-ticket would otherwise not see it. They are copied from the artifact store into
  the pass's private folder before the agent starts, so the agent opens them as local files, and
  `SymphonyElixir.QaAgent.prompt/2` names their paths.

  A ticket filed before Symphony kept its design files has none on its record: the pass gets none,
  and the prompt says no file is attached. A file whose bytes are gone from the store is logged and
  skipped: the pass runs with what is there.
  """

  require Logger

  alias SymphonyElixir.{Artifacts, DesignAttachments, TicketPlan}
  alias SymphonyElixir.Linear.Issue

  @folder "design"

  @type file :: %{issue: String.t(), title: String.t(), path: Path.t()}

  @doc """
  Copies the design files on the record of `issue` and of its parent into `<dir>/#{@folder}/` and
  returns them, the ticket's first.
  """
  @spec fetch(Issue.t(), Path.t()) :: [file()]
  def fetch(%Issue{id: issue_id} = issue, dir) when is_binary(issue_id) do
    target = Path.join(dir, @folder)

    for {owner, fallback} <- [{issue_id, issue.identifier}, {TicketPlan.parent_id(issue_id), "parent"}],
        stored <- DesignAttachments.list(owner),
        file = place(stored, stored.identifier || fallback, target),
        do: file
  end

  def fetch(_issue, _dir), do: []

  defp place(%{title: title, extension: extension, artifact: artifact}, identifier, target) do
    path = Path.join(target, file_name(identifier, title, extension))

    with {:ok, source} <- Artifacts.path(artifact),
         :ok <- File.mkdir_p(target),
         :ok <- File.cp(source, path) do
      %{issue: identifier, title: title, path: path}
    else
      {:error, reason} ->
        Logger.warning("QA could not place the design file #{inspect(title)} of #{identifier}: #{inspect(reason)}")
        nil
    end
  end

  defp file_name(identifier, title, extension) do
    base = title |> Path.basename() |> Path.rootname() |> safe_name()
    "#{safe_name(identifier)}-#{if base == "", do: "file", else: base}#{extension}"
  end

  defp safe_name(name), do: name |> String.replace(~r/[^A-Za-z0-9._-]+/, "_") |> String.replace(~r/^[_.]+|[_.]+$/, "")
end
