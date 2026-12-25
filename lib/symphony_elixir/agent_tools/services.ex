defmodule SymphonyElixir.AgentTools.Services do
  @moduledoc """
  The Conductor's `services` tool: what `SymphonyElixir.TicketServices.read/3` reads of the
  services of the turn's ticket (a database, a cache, a queue), for all of them or the one named.
  It is the read a run's agent has in its sandbox (`SymphonyElixir.Runner.RunServices`), for the
  ticket: each service's `declared` (in the repository's manifest), `attached` (the ticket's runs
  start with it), `running` (in the run that is working now), and its host, port and variables.

  The catalogue is the manifest of the repository's base branch, read from Symphony's clone
  (`SymphonyElixir.RemoteRuns.RepoClone`); a repository with no clone or no manifest has an empty
  one, and the attached and running services are still read.
  """

  alias SymphonyElixir.AgentTools.FailureAnswer
  alias SymphonyElixir.AgentTools.TicketRepo
  alias SymphonyElixir.{Config, RepoManifest, TicketServices}
  alias SymphonyElixir.RemoteRuns.RepoClone

  @tool_name "services"

  @type error :: {:services, %{String.t() => String.t()}}

  @doc "The tool's input schema, as `SymphonyElixir.Codex.DynamicTool` lists it."
  @spec tool_spec() :: map()
  def tool_spec do
    %{
      "name" => @tool_name,
      "description" =>
        "The services of this ticket's runs (databases, caches, queues): for each, whether the repository's manifest declares it, whether it is attached " <>
          "(the ticket's runs start with it), whether it is running in the run that works now, and its host, port and the variables its clients read " <>
          "(REDIS_URL, DATABASE_URL, ...). Name one to read only it.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "service" => %{"type" => "string", "description" => "Read only this one: a name the manifest declares, a known name (redis, postgres, ...) or a Docker Hub image."}
        }
      }
    }
  end

  @doc "The arguments the tool takes, as `SymphonyElixir.Codex.DynamicTool` checks them."
  @spec tool_arguments() :: %{String.t() => [String.t()]}
  def tool_arguments, do: %{@tool_name => ["service"]}

  @doc """
  Runs `services` with `args` for the session `context`. `opts`: `services_manifest` reads the
  manifest of a repository key (the base branch's, from Symphony's clone, by default).
  """
  @spec read(map(), map(), keyword()) :: {:ok, map()} | {:error, error()}
  def read(context, args, opts) do
    name = with name when is_binary(name) <- Map.get(args, "service"), trimmed when trimmed != "" <- String.trim(name), do: trimmed, else: (_none -> nil)

    with {:ok, ticket} <- ticket(context),
         manifest = Keyword.get(opts, :services_manifest, &manifest/1).(ticket.repo_key),
         {:ok, services} <- TicketServices.read(ticket.issue_id, manifest, name) do
      {:ok, if(name, do: hd(services), else: %{"services" => services})}
    else
      {:error, detail} when is_binary(detail) -> {:error, {:services, %{"code" => "invalid_service", "message" => detail}}}
      {:error, _refusal} = refused -> refused
    end
  end

  defp ticket(context) do
    with {:error, reason} <- TicketRepo.ticket(context) do
      {:error, {:services, %{"code" => "no_repo", "message" => FailureAnswer.words({:ticket_repo, reason})}}}
    end
  end

  defp manifest(repo_key) do
    with {:ok, clone} <- RepoClone.path(repo_key),
         {:ok, %RepoManifest{} = manifest} <- RepoManifest.read(clone, "origin/" <> Config.base_branch(repo_key)) do
      manifest
    else
      _none -> nil
    end
  end
end
