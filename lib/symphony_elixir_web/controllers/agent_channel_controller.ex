defmodule SymphonyElixirWeb.AgentChannelController do
  @moduledoc """
  The agent channel: what a host's agent (`host_agent/`) calls, apart from the control API. A host
  reaches it over the tailnet (`SymphonyElixir.Infrastructure.AgentUrl`).

      POST /agent/enrol          {token, name, agent_version?}   -> {"host_id", "agent_credential"}
      GET  /agent/manifest                                       -> {"id", "projects": [{name, files, secrets, services}]}
      GET  /agent/secrets?name=  (a secret a project names)      -> {"name", "value"}
      POST /agent/report         {status, host_manifest_id, services, machine, error?, agent_version?} -> {"host_id", "reported_at"}
      GET  /agent/binary/:arch   (amd64, arm64, darwin-arm64)    -> the agent's binary
      GET  /agent/runner/:tree/:arch  (darwin-arm64)              -> the runner release's tarball

  Enrolment trades the single-use token cloud-init carried for the agent's credential, answered
  once; every other call but the binary's needs that credential (`SymphonyElixirWeb.Plugs.AgentCredential`).
  The binary holds no secret, so it needs none: cloud-init downloads it before the agent enrols. The
  router keeps Phoenix from logging these calls' parameters (`log: false`). A refusal is
  `{"error": {"code", "message"}}`: `401` for a token that cannot enrol, `404` for a secret, a
  binary or a runner there is none of, `422` for the rest.
  """

  use Phoenix.Controller, formats: [:json]

  alias Plug.Conn
  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{AgentBinary, RunnerTarball}

  @token_refusals [:invalid_enrolment_token, :enrolment_token_used, :enrolment_token_expired]

  @spec enrol(Conn.t(), map()) :: Conn.t()
  def enrol(conn, %{"token" => token} = params) when is_binary(token) do
    case Infrastructure.enrol_host(token, Map.take(params, ~w(name agent_version))) do
      {:ok, %{host: host, agent_credential: credential}} -> json(conn, %{host_id: host.id, agent_credential: credential})
      {:error, reason} when reason in @token_refusals -> refuse(conn, 401, reason)
      {:error, reason} -> refuse(conn, 422, reason)
    end
  end

  def enrol(conn, _params), do: refuse(conn, 422, :missing_token)

  @spec manifest(Conn.t(), map()) :: Conn.t()
  def manifest(conn, _params) do
    case Infrastructure.manifest_for_host(conn.assigns.host.id) do
      {:ok, manifest} -> json(conn, %{id: manifest.id, projects: manifest.projects})
      {:error, reason} -> refuse(conn, 422, reason)
    end
  end

  @spec secret(Conn.t(), map()) :: Conn.t()
  def secret(conn, %{"name" => name, "run_id" => run_id}) when is_binary(name) and is_binary(run_id) do
    case Infrastructure.run_secret(conn.assigns.host.id, run_id, name) do
      {:ok, value} -> json(conn, %{name: name, value: value})
      {:error, :not_found} -> refuse(conn, 404, :not_found)
    end
  end

  def secret(conn, %{"name" => name}) when is_binary(name) do
    case Infrastructure.agent_secret(conn.assigns.host.id, name) do
      {:ok, value} -> json(conn, %{name: name, value: value})
      {:error, :not_found} -> refuse(conn, 404, :not_found)
    end
  end

  def secret(conn, _params), do: refuse(conn, 422, :missing_name)

  @spec report(Conn.t(), map()) :: Conn.t()
  def report(conn, params) do
    case Infrastructure.report_host(conn.assigns.host.id, params) do
      {:ok, host} -> json(conn, %{host_id: host.id, reported_at: host.last_reported_at})
      {:error, reason} -> refuse(conn, 422, reason)
    end
  end

  @spec binary(Conn.t(), map()) :: Conn.t()
  def binary(conn, %{"arch" => arch}) do
    case AgentBinary.path(arch) do
      {:ok, path} ->
        conn
        |> put_resp_content_type("application/octet-stream")
        |> send_file(200, path)

      {:error, reason} ->
        refuse(conn, 404, reason)
    end
  end

  @spec runner(Conn.t(), map()) :: Conn.t()
  def runner(conn, %{"tree" => tree, "arch" => arch}) do
    case RunnerTarball.path(tree, arch) do
      {:ok, path} ->
        conn
        |> put_resp_content_type("application/gzip", nil)
        |> send_file(200, path)

      {:error, reason} ->
        refuse(conn, 404, reason)
    end
  end

  defp refuse(conn, status, reason) do
    code = if is_tuple(reason), do: elem(reason, 0), else: reason

    conn
    |> put_status(status)
    |> json(%{error: %{code: to_string(code), message: "The agent channel refused the request (#{code})."}})
  end
end
