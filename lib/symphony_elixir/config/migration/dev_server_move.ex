defmodule SymphonyElixir.Config.Migration.DevServerMove do
  @moduledoc """
  Takes a settings file off the descriptions of the server a Mac app QA pass started beside the
  app. QA passes run on hosts now, and the server a pass starts is a product of the repository's
  manifest (`app.needs`), so these descriptions go:

  - every playbook's `dev_server` and `live` keys, the two first descriptions (TP-1663);
  - `verification.dev_server`, when a `macos_app` playbook had `live` or `dev_server: true`, or its
    `runs` rule is `every_qa_pass` or `live_qa_pass`, the rules TP-1663 gave them. Such a server
    never ran on Symphony's host, so it is dropped rather than kept as `symphony_host`, which would
    start it there on every agent run while verification is on. A `verification` left empty goes
    with it.

  `migrate/1` is the change on a parsed, string-keyed map: `SymphonyElixir.Config.RepoWorkflowSchema`
  applies it when a repository's `WORKFLOW.md` loads, in memory, so an older file (Job Search Hub's,
  or an open ticket's branch) keeps working with no edit. `plan/4` rewrites a `symphony.yml`'s text
  the same way, for `SymphonyElixir.Config.Migration`.
  """

  alias SymphonyElixir.Config.Migration.Lines

  @ticket "feat/remote-runs"
  @playbook_keys ~w(dev_server live)
  @retired_runs ~w(every_qa_pass live_qa_pass)

  @doc """
  Whether a playbook of `document` still has `dev_server` or `live`, or its
  `verification.dev_server.runs` is a retired rule.
  """
  @spec needed?(map()) :: boolean()
  def needed?(document) when is_map(document) do
    retired_runs?(document) or
      document
      |> playbooks()
      |> Enum.any?(fn {_kind, playbook} -> is_map(playbook) and Enum.any?(@playbook_keys, &Map.has_key?(playbook, &1)) end)
  end

  @doc "`document` (string keys) without the playbook keys and the QA pass's server."
  @spec migrate(map()) :: map()
  def migrate(document) when is_map(document) do
    if needed?(document), do: do_migrate(document), else: document
  end

  defp do_migrate(document) do
    playbooks = playbooks(document)
    document = if qa_server?(document), do: drop_dev_server(document), else: document

    cleaned = Map.new(playbooks, fn {kind, playbook} -> {kind, if(is_map(playbook), do: Map.drop(playbook, @playbook_keys), else: playbook)} end)
    put_in_map(document, ["auto_review", "playbooks"], cleaned)
  end

  # Whether `verification.dev_server` describes the server a Mac app QA pass started: a `live`
  # block or `dev_server: true` on the `macos_app` playbook, or a retired `runs` rule.
  defp qa_server?(document) do
    retired_runs?(document) or
      case Map.get(playbooks(document), "macos_app") do
        %{"live" => live} when is_map(live) -> true
        %{"dev_server" => true} -> true
        _other -> false
      end
  end

  defp retired_runs?(document), do: get_in_map(document, ["verification", "dev_server", "runs"]) in @retired_runs

  defp drop_dev_server(document) do
    case Map.get(document, "verification") do
      %{"dev_server" => _dev_server} = verification when map_size(verification) == 1 -> Map.delete(document, "verification")
      %{} = verification -> Map.put(document, "verification", Map.delete(verification, "dev_server"))
      _none -> document
    end
  end

  @doc """
  `text` (a `symphony.yml`, `document` parsed) rewritten as `migrate/1` says, touching only the
  lines of the keys that go, with a comment naming the change where the first was and `backup`, the
  file as it was. An error names a key the rewrite could not remove (one written inside `{...}`).
  """
  @spec plan(String.t(), map(), String.t(), String.t()) ::
          {:ok, String.t(), [String.t()]} | {:error, {:not_migrated, [{String.t(), pos_integer() | nil}]}}
  def plan(text, document, backup, version) when is_binary(text) and is_map(document) do
    expected = migrate(document)
    lines = String.split(text, "\n")
    entries = Lines.key_entries(lines)
    note = note(document, version)
    comment = "# Symphony: #{note} (#{@ticket}). The file as it was: #{backup}."

    removed = removed_entries(entries, document, expected)
    edits = removal_edits(removed, lines, comment) ++ emptied_parents(removed, entries, lines)
    migrated = lines |> Lines.apply_edits(edits) |> Enum.join("\n")

    case YamlElixir.read_from_string(migrated) do
      {:ok, ^expected} -> {:ok, migrated, [note]}
      _not_removed -> {:error, {:not_migrated, unmoved(entries, document)}}
    end
  end

  defp note(document, version) do
    if qa_server?(document) do
      "v#{version} removed `verification.dev_server` and the macos_app playbook's `dev_server` and `live` keys from your settings: " <>
        "the server a QA pass starts is a product of the repo manifest (`app.needs`), and this one never ran on Symphony's host"
    else
      "v#{version} removed the macos_app playbook's `dev_server` and `live` keys from your settings: " <>
        "the server a QA pass starts is a product of the repo manifest (`app.needs`)"
    end
  end

  # The playbook keys that go, and `verification.dev_server` (or `verification`, when it held
  # nothing else) when the move drops the server.
  defp removed_entries(entries, document, expected) do
    server_gone? = Map.has_key?(get_map(document, ["verification"]), "dev_server") and not Map.has_key?(get_map(expected, ["verification"]), "dev_server")
    verification_gone? = Map.has_key?(document, "verification") and not Map.has_key?(expected, "verification")

    Enum.filter(entries, fn entry ->
      case String.split(entry.path, ".") do
        ["auto_review", "playbooks", _kind, key] -> key in @playbook_keys
        ["verification"] -> verification_gone?
        ["verification", "dev_server"] -> server_gone? and not verification_gone?
        _other -> false
      end
    end)
  end

  defp removal_edits(removed, lines, comment) do
    removed
    |> Enum.with_index()
    |> Enum.map(fn {entry, position} ->
      insert = if position == 0, do: [String.duplicate(" ", entry.column) <> comment], else: []
      {entry.index, Lines.block_length(lines, entry), insert}
    end)
  end

  # A playbook whose every key goes is left as `{}`, so it still reads as the empty map `migrate/1`
  # makes.
  defp emptied_parents(removed, entries, lines) do
    removed_indexes = MapSet.new(removed, & &1.index)

    for parent <- entries,
        String.starts_with?(parent.path, "auto_review."),
        not MapSet.member?(removed_indexes, parent.index),
        children = Enum.filter(entries, &(&1.parent == parent.index)),
        children != [],
        Enum.all?(children, &MapSet.member?(removed_indexes, &1.index)) do
      {parent.index, 1, [String.trim_trailing(Enum.at(lines, parent.index)) <> " {}"]}
    end
  end

  defp unmoved(entries, document) do
    lines = Map.new(entries, &{&1.path, &1.index + 1})

    server =
      if qa_server?(document) and Map.has_key?(get_map(document, ["verification"]), "dev_server"),
        do: [{"verification.dev_server", Map.get(lines, "verification.dev_server") || Map.get(lines, "verification")}],
        else: []

    server ++
      for {kind, playbook} <- document |> playbooks() |> Enum.sort(), is_map(playbook), key <- @playbook_keys, Map.has_key?(playbook, key) do
        path = "auto_review.playbooks.#{kind}.#{key}"
        {path, Map.get(lines, path) || Map.get(lines, "auto_review.playbooks.#{kind}") || Map.get(lines, "auto_review.playbooks") || Map.get(lines, "auto_review")}
      end
  end

  defp playbooks(document) do
    case get_in_map(document, ["auto_review", "playbooks"]) do
      %{} = playbooks -> playbooks
      _none -> %{}
    end
  end

  defp get_in_map(value, []), do: value
  defp get_in_map(%{} = map, [key | path]), do: get_in_map(Map.get(map, key), path)
  defp get_in_map(_value, _path), do: nil

  defp get_map(document, path) do
    case get_in_map(document, path) do
      %{} = map -> map
      _none -> %{}
    end
  end

  defp put_in_map(map, [key], value), do: Map.put(map, key, value)
  defp put_in_map(map, [key | path], value), do: Map.put(map, key, put_in_map(get_map(map, [key]), path, value))
end
