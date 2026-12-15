defmodule SymphonyElixir.ReviewAgent.MapSlice do
  @moduledoc """
  The slice of the repository's architecture map the pull request's diff touches
  (`SymphonyElixir.RepoManifest.Slice.build_from_files/2`), as the reviewer's prompt carries it: the
  map as the reviewed head holds it, cut by the changed files, so the review can confirm that every
  connection the change touches was checked on both sides.
  """

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Slice

  @manifest_path ".symphony/manifest.yml"

  @doc """
  The prompt's section for the review's `source` (`SymphonyElixir.ReviewAgent.Context.build/5`: its
  `head_file` reader and `changed_paths`); empty when the head holds no map Symphony can read.
  """
  @spec prompt_section(map()) :: String.t()
  def prompt_section(%{head_file: head_file, changed_paths: changed_paths}) when is_function(head_file, 1) do
    with {:ok, yaml} <- head_file.(@manifest_path),
         {:ok, %RepoManifest{} = manifest} <- RepoManifest.parse(yaml) do
      section(Slice.build_from_files(manifest, changed_paths))
    else
      _none -> ""
    end
  end

  def prompt_section(_source), do: ""

  defp section(%{parts: []}), do: ""

  defp section(slice) do
    """
    The slice of the repository's architecture map this change touches (`.symphony/manifest.yml` at the reviewed head), as data: its parts in flow order, every connection touching them in both directions with the scenarios covering it, the scenarios crossing them, and how each part is delivered. Confirm that the trace checked every connection in it on both sides (the contract each side holds, the test or scenario that covers it), and treat a connection the change crosses that the slice lacks as a gap:
    #{Jason.encode!(Map.delete(slice, :unknown), pretty: true)}

    """
  end
end
