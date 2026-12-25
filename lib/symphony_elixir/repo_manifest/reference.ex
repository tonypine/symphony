defmodule SymphonyElixir.RepoManifest.Reference do
  @moduledoc """
  The repository manifest's reference (`docs/design/repo-manifest/README.md`) by section, so a reader
  takes the part it needs. A section is a heading of the document, or a paragraph that opens with its
  name in bold (`**Deploy.**`), up to the next of either; its name is that title in dash-case. The
  file is read when this module is compiled, so the runner's release in a sandbox holds it.
  """

  @path Path.expand("../../../docs/design/repo-manifest/README.md", __DIR__)
  @external_resource @path
  @text File.read!(@path)
  @opening ~r/^(?=\#{2,4} |\*\*[A-Z][^*\n]*\.\*\*)/m
  @title ~r/^(?:\#{2,4} (?:\d+\. )?|\*\*)(.+?)(?: \([^)]*\))?(?:\.\*\*.*)?$/

  @typedoc "One section: its name, its title and its text."
  @type section :: %{name: String.t(), title: String.t(), text: String.t()}

  @doc "The sections of the reference, in the document's order. The document's own title is none of them."
  @spec sections() :: [section()]
  def sections do
    [_document_title | sections] = Regex.split(@opening, @text)

    for text <- sections do
      [_line, title] = Regex.run(@title, text |> String.split("\n", parts: 2) |> hd())
      %{name: name(title), title: title, text: String.trim(text)}
    end
  end

  defp name(title), do: title |> String.downcase() |> String.replace("'s", "") |> String.replace(~r/^(the|a) /, "") |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-")
end
