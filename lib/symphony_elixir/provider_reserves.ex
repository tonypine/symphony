defmodule SymphonyElixir.ProviderReserves do
  @moduledoc """
  Sets a provider's reserve (`execution.providers.<provider>.reserve`) in Symphony's own
  `symphony.yml`, for the Director's "Stop new runs at" when the app names no `symphony.yml` of
  its own (TP-1719): the app asks the server, which writes its file.

  The reserve comes as a whole percent from 1 to 100, the app's unit (`ProviderReserve.percent`),
  or nil for no reserve, and is written as the share the file holds (95 is `0.95`, nil is `null`)
  by editing that one line (`SymphonyElixir.Config.LineEditor`), as the slot count is. Refused,
  with the file left as it is:

    * a provider whose usage Symphony doesn't read (`SymphonyElixir.Providers.usage_readable/0`),
      so it takes no reserve, or a value that isn't a whole percent from 1 to 100
      (`{:error, {:invalid, message}}`);
    * a file the editor can't change (`{:error, {:config, message}}`).

  After the write, in the same call, the orchestrator reads the reserves again
  (`SymphonyElixir.Orchestrator.reserves_changed/1`), so the provider's holds are decided again at
  once and a state read made after the answer shows the new reserve.
  """

  require Logger

  alias SymphonyElixir.{AgentProviders, Orchestrator, Providers, Workflow}
  alias SymphonyElixir.Config.{Cache, LineEditor}

  @percent_range 1..100

  @type error :: {:invalid, String.t()} | {:config, String.t()}

  @doc """
  Sets the reserve of `provider` to `percent` (nil for none), as the moduledoc says. Answers the
  provider, the reserve as a share (`reserve`, nil for none) and as a whole percent (`percent`).

  Options: `:orchestrator` (told of the change, default `SymphonyElixir.Orchestrator`), `:file`
  (the `symphony.yml` to write, default `SymphonyElixir.Workflow.symphony_file_path/0`).
  """
  @spec set(String.t(), term(), keyword()) :: {:ok, map()} | {:error, error()}
  def set(provider, percent, opts) when is_binary(provider) do
    file = Keyword.get_lazy(opts, :file, &Workflow.symphony_file_path/0)

    with :ok <- takes_reserve(provider),
         {:ok, share} <- share(percent),
         :ok <- write(file, provider, share) do
      Orchestrator.reserves_changed(Keyword.get(opts, :orchestrator, Orchestrator))
      Logger.info("Director set_reserve provider=#{provider} reserve=#{share}")
      reserve = if share == "null", do: nil, else: percent / 100

      {:ok, %{action: "set_reserve", provider: provider, reserve: reserve, percent: percent}}
    end
  end

  defp takes_reserve(provider) do
    if provider in Providers.usage_readable() do
      :ok
    else
      {:error, {:invalid, "Symphony can't read #{AgentProviders.display_name(provider)}'s usage, so it takes no reserve."}}
    end
  end

  defp share(nil), do: {:ok, "null"}
  defp share(100), do: {:ok, "1"}
  defp share(percent) when is_integer(percent) and percent in @percent_range, do: {:ok, Float.to_string(percent / 100)}

  defp share(percent),
    do: {:error, {:invalid, "#{inspect(percent)} is not a reserve: use a whole percent from #{@percent_range.first} to #{@percent_range.last}, or null for none."}}

  defp write(file, provider, share) do
    path = ["execution", "providers", provider, "reserve"]

    case LineEditor.write(file, [{path, share}]) do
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
