defmodule SymphonyElixir.RepoManifest.Schema do
  @moduledoc """
  The repo manifest's JSON schemas, resolved once each into `:persistent_term`, and validation of a
  parsed manifest against one: the current format's (`priv/manifest.schema.json`, v7) and the
  previous ones' (`priv/manifest.v6.schema.json`, `priv/manifest.v5.schema.json`), which an older
  manifest is checked against before `SymphonyElixir.RepoManifest.Upgrade` makes it a v7 one. The
  files are read when this module is compiled (`@external_resource`): an escript holds no `priv/`
  folder to read them from at run time.

  The file declares draft 2020-12 (the design tools validate it with that draft), which
  `ex_json_schema` does not resolve. The keywords the schema uses (`$defs` through
  `$ref` pointers, `const`, `if`, `allOf`) mean the same in draft 7, so the schema is
  resolved as draft 7 and nothing in it is weakened.

  A problem is `<place>: <what is wrong>`, the place a JSON pointer into the document. A failed
  if/then rule, which the validator reports only as the index of the rule, is written as the rule:
  what the document matches and what it must then also match. A value outside an enum is answered
  with the values the enum allows.
  """

  @draft_seven "http://json-schema.org/draft-07/schema#"
  @priv Path.expand("../../../priv", __DIR__)
  @documents (for {version, file} <- %{7 => "manifest.schema.json", 6 => "manifest.v6.schema.json", 5 => "manifest.v5.schema.json"}, into: %{} do
                path = Path.join(@priv, file)
                @external_resource path
                {version, path |> File.read!() |> Jason.decode!() |> Map.put("$schema", @draft_seven)}
              end)

  @typedoc "A manifest format Symphony has a schema for: the current one (7) or one it upgrades (5, 6)."
  @type version :: 5 | 6 | 7

  @doc "The JSON schema of format `version`, as a decoded document."
  @spec document(version) :: map()
  def document(version) when is_map_key(@documents, version), do: Map.fetch!(@documents, version)

  @doc """
  What the current format's schema says of the `place` (a JSON pointer into a manifest) a `problem`
  is at: the description of the property the problem says is missing, else of the place, else of the
  nearest thing around it. Nil when the schema describes none.
  """
  @spec rule(String.t(), String.t()) :: String.t() | nil
  def rule("#" <> _rest = place, problem) do
    root = document(7)
    missing = for [_all, name] <- Regex.scan(~r/^Required property (\S+) was not present/, problem), do: name

    ((place |> String.split("/") |> tl()) ++ missing)
    |> Enum.scan(root, &(&2 |> below(&1, root) |> deref(root)))
    |> Enum.reverse()
    |> Enum.find_value(& &1["description"])
  end

  def rule(_no_pointer, _problem), do: nil

  @doc "Validates `document` against the schema of format `version`."
  @spec validate(term, version) :: :ok | {:error, [String.t()]}
  def validate(document, version) when is_map_key(@documents, version) do
    case ExJsonSchema.Validator.validate(resolved(version), document) do
      :ok -> :ok
      {:error, errors} -> {:error, errors |> drop_wrappers() |> Enum.map(&format_error(&1, version))}
    end
  end

  defp resolved(version) do
    key = {__MODULE__, :resolved, version}

    case :persistent_term.get(key, nil) do
      nil ->
        schema = @documents |> Map.fetch!(version) |> ExJsonSchema.Schema.resolve()
        :persistent_term.put(key, schema)
        schema

      schema ->
        schema
    end
  end

  # allOf reports itself on top of the failures inside it; keep it only when it is all there is
  # (a failed if/then reports no inner error).
  defp drop_wrappers(errors) do
    case Enum.reject(errors, &allof_wrapper?/1) do
      [] -> errors
      specific -> specific
    end
  end

  defp allof_wrapper?({message, _path}), do: message =~ ~r/^Expected all of the schemata to match/

  @failed_rules ~r/^Expected all of the schemata to match, but the schemata at the following indexes did not: ([\d, ]+)\.$/

  # A failed if/then is reported as the index of its rule alone, and a value outside an enum without
  # the enum: the rule and the allowed values are named instead.
  defp format_error({message, path}, version) do
    root = Map.fetch!(@documents, version)
    node = path |> String.split("/") |> tl() |> Enum.reduce(root, &below(&2, &1, root)) |> deref(root)

    case {Regex.run(@failed_rules, message), node["enum"]} do
      {[_all, indexes], _enum} -> "#{path}: #{rules(node, indexes) || message}"
      {nil, [_ | _] = allowed} when message == "Value is not allowed in enum." -> "#{path}: must be one of #{Enum.join(allowed, ", ")}"
      _other -> "#{path}: #{message}"
    end
  end

  # The if/then rules at `indexes` of the schema `node` the document's place is checked by.
  defp rules(node, indexes) do
    texts =
      for index <- String.split(indexes, ", "), %{"if" => condition, "then" => consequence} <- [Enum.at(node["allOf"] || [], String.to_integer(index))] do
        "what matches #{Jason.encode!(condition)} must also match #{Jason.encode!(consequence)}"
      end

    if texts != [], do: Enum.join(texts, "; ")
  end

  defp below(node, segment, root) do
    node = deref(node, root)
    if segment =~ ~r/^\d+$/, do: node["items"] || %{}, else: get_in(node, ["properties", segment]) || %{}
  end

  defp deref(%{"$ref" => "#/$defs/" <> name}, root), do: root["$defs"][name]
  defp deref(node, _root), do: node
end
