defmodule SymphonyElixir.QaAgent.DesignReferences do
  @moduledoc """
  What a QA pass judges a repository's interface against when no Screens of the ticket cover it
  (`SymphonyElixir.QaAgent`'s design section): the design documents the repository's manifest
  declares (`design_documents`), else the app's existing screens and, when the repository has one,
  its component catalog. Nothing here is Symphony's to assume: a repository that declares no
  document has none.
  """

  alias SymphonyElixir.{RepoManifest, Workspace}

  require Logger

  @typedoc "The declared documents the pass's checkout holds, and whether the repository has a component catalog."
  @type t :: %{documents: [RepoManifest.design_document()], catalog?: boolean()}

  @doc "The references of a repository that declares no document and has no catalog."
  @spec none() :: t()
  def none, do: %{documents: [], catalog?: false}

  @doc """
  The references of the tree at `commit` in `clone`, whose manifest is `manifest` (nil when none
  could be read). A document the manifest names and the tree lacks is left out, so no prompt names a
  file its checkout does not have.
  """
  @spec read(RepoManifest.t() | nil, Path.t(), String.t()) :: t()
  def read(nil, _clone, _commit), do: none()

  def read(%RepoManifest{} = manifest, clone, commit) do
    {documents, missing} = Enum.split_with(manifest.design_documents, &in_tree?(clone, commit, &1.path))
    if missing != [], do: Logger.warning("QA leaves out design documents the manifest at #{commit} names and its tree lacks: #{Enum.map_join(missing, ", ", & &1.path)}")
    %{documents: documents, catalog?: Enum.any?(manifest.parts, &(&1.kind == :catalog))}
  end

  defp in_tree?(clone, commit, path), do: match?({_output, 0}, Workspace.safe_git(["-C", clone, "cat-file", "-e", "#{commit}:#{path}"]))

  @doc "The design list's entry for `references`: the declared documents by path, or that there are none and what stands in."
  @spec list_entry(t()) :: String.t()
  def list_entry(%{documents: [_ | _] = documents}) do
    "The repository's design documents, in this checkout:\n" <> Enum.map_join(documents, "\n", &"   - `#{&1.path}`: #{&1.covers}")
  end

  def list_entry(%{documents: [], catalog?: catalog?}) do
    """
    The app's existing screens: the pages this change leaves as they were#{if catalog?, do: ", and the changed stories of its component catalog"}. This
       repository declares no design document, which blocks nothing: do not look for one, and name none.
       Say in `details` which of its screens#{if catalog?, do: " or stories"} you compared with.\
    """
  end
end
