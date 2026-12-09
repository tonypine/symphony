defmodule SymphonyElixir.RepoManifest.Schema do
  @moduledoc """
  The repo manifest's JSON schemas, resolved once each into `:persistent_term`, and validation of a
  parsed manifest against one: the current format's (`priv/manifest.schema.json`, v6) and the
  previous one's (`priv/manifest.v5.schema.json`), which a v5 manifest is checked against before
  `SymphonyElixir.RepoManifest.Upgrade` makes it a v6 one. Both files are read when this module is
  compiled (`@external_resource`): an escript holds no `priv/` folder to read them from at run time.

  The file declares draft 2020-12 (the design tools validate it with that draft), which
  `ex_json_schema` does not resolve. The keywords the schema uses (`$defs` through
  `$ref` pointers, `const`, `if`, `allOf`) mean the same in draft 7, so the schema is
  resolved as draft 7 and nothing in it is weakened.
  """

  @draft_seven "http://json-schema.org/draft-07/schema#"
  @priv Path.expand("../../../priv", __DIR__)
  @documents (for {version, file} <- %{6 => "manifest.schema.json", 5 => "manifest.v5.schema.json"}, into: %{} do
                path = Path.join(@priv, file)
                @external_resource path
                {version, path |> File.read!() |> Jason.decode!() |> Map.put("$schema", @draft_seven)}
              end)

  @typedoc "A manifest format Symphony has a schema for: the current one (6) or the one it upgrades (5)."
  @type version :: 5 | 6

  @doc "Validates `document` against the schema of format `version`."
  @spec validate(term, version) :: :ok | {:error, [String.t()]}
  def validate(document, version) when is_map_key(@documents, version) do
    case ExJsonSchema.Validator.validate(resolved(version), document) do
      :ok -> :ok
      {:error, errors} -> {:error, errors |> drop_wrappers() |> Enum.map(&format_error/1)}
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

  defp format_error({message, path}), do: "#{path}: #{message}"
end
