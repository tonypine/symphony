defmodule SymphonyElixir.AgentRootCertificates do
  @moduledoc """
  The certificate authorities a local agent's tools trust on macOS: all of macOS's own, as one file
  named in `SSL_CERT_FILE`.

  macOS's `/etc/ssl/cert.pem` holds only some of the authorities the system trusts. Outside a sandbox
  `curl` asks the system's trust service for the rest. An agent's sandbox can't reach that service, so
  `curl`, Python and OpenSSL's tools refuse a site whose authority is only there, though its certificate
  is good, and the agent turns the check off to go on.

  The file is `root-certificates.pem` in Symphony's cache folder (`~/Library/Caches/symphony`), which a
  sandbox may read and never write. Each launch compares it with what macOS holds then, so a system
  update or a deleted file needs nothing else.

  An `SSL_CERT_FILE` that Symphony's own environment already names stays as it is. Other systems keep
  every authority in the file their tools read, so there it does nothing.
  """

  require Logger

  @app :symphony_elixir
  @config_key :agent_root_certificates
  @variable "SSL_CERT_FILE"
  @file_name "root-certificates.pem"
  @keychain "/System/Library/Keychains/SystemRootCertificates.keychain"
  @list_commands %{{:unix, :darwin} => {"/usr/bin/security", ["find-certificate", "-a", "-p", @keychain]}}

  @typedoc "The program that prints every authority as PEM (nil where none is needed), and the file they are kept in."
  @type config :: %{list_command: {String.t(), [String.t()]} | nil, path: Path.t()}

  @doc """
  The variable that names the authorities' file to a local agent, given Symphony's own environment, or
  an empty env when there is none to name.
  """
  @spec env(%{optional(String.t()) => String.t()}) :: %{String.t() => String.t()}
  def env(host_env), do: env(host_env, config(Application.get_env(@app, @config_key, [])))

  @doc false
  @spec env(%{optional(String.t()) => String.t()}, config()) :: %{String.t() => String.t()}
  def env(_host_env, %{list_command: nil}), do: %{}

  def env(host_env, %{list_command: {program, arguments}, path: path}) do
    with true <- Map.get(host_env, @variable, "") == "",
         {:ok, certificates} <- list(program, arguments),
         :ok <- keep(path, certificates) do
      %{@variable => path}
    else
      false ->
        %{}

      {:error, reason} ->
        Logger.warning("Agents trust only the authorities of the system's certificate file: macOS's whole list could not be kept at #{path}: #{reason}")
        %{}
    end
  end

  @doc false
  @spec config(keyword()) :: config()
  def config(overrides) do
    %{
      list_command: Keyword.get(overrides, :list_command, @list_commands[:os.type()]),
      path: Keyword.get_lazy(overrides, :path, fn -> Path.join(:filename.basedir(:user_cache, "symphony"), @file_name) end)
    }
  end

  defp list(program, arguments) do
    case System.cmd(program, arguments, stderr_to_stdout: true) do
      {"-----BEGIN CERTIFICATE-----" <> _rest = certificates, 0} -> {:ok, certificates}
      {output, status} -> {:error, "#{program} answered no certificate (exit #{status}): #{String.slice(output, 0, 500)}"}
    end
  end

  # Agents read the file as they run, so a new one is written beside it and renamed into place whole.
  defp keep(path, certificates) do
    if File.read(path) == {:ok, certificates}, do: :ok, else: replace(path, certificates)
  end

  defp replace(path, certificates) do
    new = "#{path}.#{System.unique_integer([:positive])}.new"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(new, certificates),
         :ok <- File.rename(new, path) do
      :ok
    else
      {:error, reason} -> {:error, "#{:file.format_error(reason)}"}
    end
  end
end
