defmodule SymphonyElixir.ProviderBaseUrls do
  @moduledoc """
  Sets the endpoint claude reaches Anthropic at (`execution.providers.anthropic.base_url`, set as
  `ANTHROPIC_BASE_URL` in its runs) in Symphony's own `symphony.yml`, for Factory › Providers when
  the app names no `symphony.yml` of its own: the app asks the server, which writes its file, as it
  does a reserve (`SymphonyElixir.ProviderReserves`).

  The address is an `http://` or `https://` one with a host, written quoted (a trailing slash
  dropped), or nil (or blank) for claude's own endpoint, written `null`, by editing that one line
  (`SymphonyElixir.Config.LineEditor`). Refused, with the file left as it is:

    * a provider other than Anthropic, or a value that is not such an address
      (`{:error, {:invalid, message}}`);
    * a file the editor can't change (`{:error, {:config, message}}`).

  The next run reads the new address; a run in flight keeps the one it started with.
  """

  require Logger

  alias SymphonyElixir.{AgentProviders, Workflow}
  alias SymphonyElixir.Config.{Cache, LineEditor}

  @providers ["anthropic"]

  @type error :: {:invalid, String.t()} | {:config, String.t()}

  @doc """
  Sets the endpoint of `provider` to `url` (nil for claude's own), as the moduledoc says. Answers
  the provider and the address now in force (`base_url`, nil for none).

  Options: `:file` (the `symphony.yml` to write, default
  `SymphonyElixir.Workflow.symphony_file_path/0`).
  """
  @spec set(String.t(), term(), keyword()) :: {:ok, map()} | {:error, error()}
  def set(provider, url, opts) when is_binary(provider) do
    file = Keyword.get_lazy(opts, :file, &Workflow.symphony_file_path/0)

    with :ok <- takes_base_url(provider),
         {:ok, url} <- address(url),
         :ok <- write(file, provider, url) do
      Logger.info("Director set_base_url provider=#{provider} base_url=#{url || "none"}")
      {:ok, %{action: "set_base_url", provider: provider, base_url: url}}
    end
  end

  defp takes_base_url(provider) when provider in @providers, do: :ok

  defp takes_base_url(provider),
    do: {:error, {:invalid, "#{AgentProviders.display_name(provider)}'s endpoint is Symphony's own; only Anthropic's can be set."}}

  defp address(nil), do: {:ok, nil}

  defp address(url) when is_binary(url) do
    url = url |> String.trim() |> String.trim_trailing("/")

    case URI.new(url) do
      _blank when url == "" -> {:ok, nil}
      {:ok, %URI{scheme: scheme, host: host}} when scheme in ["http", "https"] and host not in [nil, ""] -> {:ok, url}
      _not_an_address -> address(:invalid)
    end
  end

  defp address(url), do: {:error, {:invalid, "#{inspect(url)} is not an endpoint: use an http:// or https:// address, or null for claude's own."}}

  defp write(file, provider, url) do
    path = ["execution", "providers", provider, "base_url"]
    value = if url, do: Jason.encode!(url), else: "null"

    case LineEditor.write(file, [{path, value}]) do
      # A same-second edit of the same length keeps the file's stamp, so the cache is told.
      :ok ->
        :ok = Cache.invalidate(file)

      {:error, reason} ->
        {:error, {:config, "Symphony couldn't change #{Enum.join(path, ".")} in symphony.yml (#{format_reason(reason)}); edit it by hand."}}
    end
  end

  defp format_reason({:not_a_block, key}), do: "#{key}: is not an indented block"
  defp format_reason(reason), do: inspect(reason)
end
