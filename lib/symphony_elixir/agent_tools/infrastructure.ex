defmodule SymphonyElixir.AgentTools.Infrastructure do
  @moduledoc """
  The infrastructure module's agent tools (`SymphonyElixir.Infrastructure`), offered to a coding run
  by Symphony's MCP server and the codex harness (`SymphonyElixir.Codex.DynamicTool`):

  - `infrastructure_list_hosts`: the hosts the repository's environments run on;
  - `infrastructure_get_environment`: one of the repository's environments, with its current revision;
  - `infrastructure_save_environment`: saves a new revision of one of the repository's environments;
  - `infrastructure_status`: each of the repository's environments, its status and its host's last report.

  Each calls one function of the context, for the repository of the run's ticket, read from Symphony's
  record (`SymphonyElixir.AgentTools.TicketRepo`): no tool takes a repository, so a run cannot read or
  save another repository's environment. The tools answer records as
  `SymphonyElixir.Infrastructure.Payload` shows them; a host's list of repositories is left out, since
  it names other repositories. A save records the same `infrastructure.environment_saved` event as the
  control API's.
  """

  alias SymphonyElixir.AgentTools.FailureAnswer
  alias SymphonyElixir.AgentTools.TicketRepo
  alias SymphonyElixir.Infrastructure, as: Context
  alias SymphonyElixir.Infrastructure.{EnvironmentDraft, Payload}

  @type error :: {:infrastructure, map()}

  @name_property %{"type" => "string", "description" => "The environment's name in this repository: `production`, `staging`."}

  @doc "The four tools' schemas."
  @spec tool_specs() :: [map()]
  def tool_specs do
    [
      %{
        "name" => "infrastructure_list_hosts",
        "description" =>
          "List the hosts this ticket's repository's environments run on: each host's name, provider account, region, size, ingress mode, agent version and last report. " <>
            "It takes no argument: the repository is the ticket's, and no other repository's hosts are listed.",
        "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
      },
      %{
        "name" => "infrastructure_get_environment",
        "description" =>
          "Read one environment of this ticket's repository by its name, with its current revision (services and their memory limits, addresses) and its host. " <>
            "Only the ticket's repository's environments can be read.",
        "inputSchema" => %{"type" => "object", "additionalProperties" => false, "required" => ["name"], "properties" => %{"name" => @name_property}}
      },
      %{
        "name" => "infrastructure_save_environment",
        "description" =>
          "Save an environment of this ticket's repository, creating it the first time. Nothing is deployed by it: only a person deploys. " <>
            "Its services are those of the repository's manifest; every one runs but a web app left out of `services`. Each web app that is on needs an address that is free. " <>
            "Only the ticket's repository's environments can be saved.",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["name", "host_id", "services"],
          "properties" => %{
            "name" => @name_property,
            "host_id" => %{"type" => "string", "description" => "The host it runs on (`hst_…`), from {{tool:infrastructure_list_hosts}} or the Director."},
            "services" => %{
              "type" => "object",
              "description" =>
                "Each service of the manifest that is on, with the most memory it may use: `{\"site\": {\"memory_mb\": 512}, \"postgres\": {\"memory_mb\": 1024}}`. `file-storage` also takes `storage_limit_mb`, the most its files may take (5120 when left out); it can only go up."
            },
            "addresses" => %{
              "type" => "object",
              "description" =>
                "The address of each web app that is on: its `subdomain` (empty for the domain itself), its `domain` and its `account_id` (`dpa_…`): `{\"site\": {\"subdomain\": \"shop\", \"domain\": \"example.com\", \"account_id\": \"dpa_…\"}}`."
            }
          }
        }
      },
      %{
        "name" => "infrastructure_status",
        "description" =>
          "Read where each environment of this ticket's repository stands: its status, its current and applied revision numbers, and its host with the host's last report. " <>
            "It takes no argument.",
        "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
      }
    ]
  end

  @doc "The arguments each tool takes."
  @spec tool_arguments() :: %{String.t() => [String.t()]}
  def tool_arguments do
    %{
      "infrastructure_list_hosts" => [],
      "infrastructure_get_environment" => ["name"],
      "infrastructure_save_environment" => ["name", "host_id", "services", "addresses"],
      "infrastructure_status" => []
    }
  end

  @doc "Runs the tool `tool` for the run whose session is `context`, with `args`."
  @spec call(String.t(), map(), map()) :: {:ok, map()} | {:error, error()}
  def call(tool, context, args) do
    with {:ok, %{issue_id: issue_id, repo_key: repository}} <- repository(context) do
      run(tool, repository, Map.put(args, "saved_by", saved_by(context, issue_id)))
    end
  end

  defp run("infrastructure_list_hosts", repository, _args) do
    {:ok, %{"repository" => repository, "hosts" => Enum.map(Context.hosts_for_repository(repository), &Payload.host/1)}}
  end

  defp run("infrastructure_get_environment", repository, args) do
    with {:ok, name} <- name(args),
         {:ok, view} <- refused(Context.get_environment(repository, name)) do
      {:ok, %{"repository" => repository, "environment" => Payload.environment(view), "host" => view.host && Payload.host(view.host)}}
    end
  end

  defp run("infrastructure_save_environment", repository, args) do
    with {:ok, name} <- name(args),
         {:ok, saved} <- refused(EnvironmentDraft.save(draft(repository, name, args), args["saved_by"])) do
      {:ok, %{"repository" => repository, "environment" => name, "revision" => Payload.revision(saved.revision)}}
    end
  end

  defp run("infrastructure_status", repository, _args) do
    {:ok, %{"repository" => repository, "environments" => Enum.map(Context.environments(repository), &status/1)}}
  end

  # One of that name is saved again; none is created.
  defp draft(repository, name, args) do
    environment_id = with({:ok, %{environment: environment}} <- Context.get_environment(repository, name), do: environment.id)
    draft = %{repository_id: repository, name: name, host_id: args["host_id"], services: args["services"], addresses: args["addresses"]}
    if is_binary(environment_id), do: Map.put(draft, :environment_id, environment_id), else: draft
  end

  defp status(%{environment: environment, revision: revision, host: host}) do
    applied = environment.applied_revision_id

    %{
      "name" => environment.name,
      "status" => environment.status,
      "current_revision" => revision && revision.number,
      "applied" => applied != nil and applied == environment.current_revision_id,
      "host" => host && %{"id" => host.id, "name" => host.name, "last_reported_at" => host.last_reported_at, "last_report" => host.last_report}
    }
  end

  defp repository(context) do
    case TicketRepo.ticket(context) do
      {:ok, ticket} -> {:ok, ticket}
      {:error, reason} -> refusal("no_repo", FailureAnswer.words({:ticket_repo, reason}))
    end
  end

  # Who saved a revision: the run's ticket, by its identifier when the session has it.
  defp saved_by(context, issue_id), do: "agent:" <> ((is_map(context.issue) && Map.get(context.issue, :identifier)) || issue_id)

  defp name(%{"name" => name}) when is_binary(name) and name != "", do: {:ok, name}
  defp name(_args), do: refusal("invalid_argument", "`name` is the environment's name, a non-empty string.")

  defp refused({:error, reason}), do: refusal(reason |> tag() |> to_string(), "The infrastructure module refused the call: #{Context.refusal_message(reason)}")
  defp refused(result), do: result

  defp tag(reason), do: if(is_tuple(reason), do: elem(reason, 0), else: reason)

  defp refusal(reason, message), do: {:error, {:infrastructure, %{"reason" => reason, "message" => message}}}
end
