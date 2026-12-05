defmodule SymphonyElixir.RepoManifest.Schema do
  @moduledoc """
  The repo manifest's JSON schema (`priv/manifest.schema.json`), resolved once into
  `:persistent_term`, and validation of a parsed manifest against it.

  The file declares draft 2020-12 (the design tools validate it with that draft), which
  `ex_json_schema` does not resolve. The keywords the schema uses (`$defs` through
  `$ref` pointers, `const`, `if`, `allOf`) mean the same in draft 7, so the schema is
  resolved as draft 7 and nothing in it is weakened.
  """

  @key {__MODULE__, :resolved}
  @draft_seven "http://json-schema.org/draft-07/schema#"

  @spec validate(term) :: :ok | {:error, [String.t()]}
  def validate(document) do
    case ExJsonSchema.Validator.validate(resolved(), document) do
      :ok -> :ok
      {:error, errors} -> {:error, errors |> drop_wrappers() |> Enum.map(&format_error/1)}
    end
  end

  defp resolved do
    case :persistent_term.get(@key, nil) do
      nil ->
        schema = load() |> ExJsonSchema.Schema.resolve()
        :persistent_term.put(@key, schema)
        schema

      schema ->
        schema
    end
  end

  defp load do
    :symphony_elixir
    |> :code.priv_dir()
    |> Path.join("manifest.schema.json")
    |> File.read!()
    |> Jason.decode!()
    |> Map.put("$schema", @draft_seven)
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
