defmodule SymphonyElixir.RemoteRuns.FinishedPullRequestRun do
  @moduledoc """
  What Symphony does once a pull request's run on a host ends (a run whose subject is
  `{:pull_request, ...}`, `SymphonyElixir.RemoteRuns.RunSpec`): its result is applied to the pull
  request, and no ticket is moved, since the run has none.

    * The push: the run pushed its work to the pull request's head branch as it went, through
      Symphony's git endpoint (`SymphonyElixir.RemoteRuns.GitEndpoint`), which pushes it to GitHub;
      nothing of it is left to push here.
    * The comment: Symphony comments on the pull request with the run's outcome, the head it left
      and, for a run that did not pass, its error.
    * The sandbox, made for this run alone, is removed from its host
      (`SymphonyElixir.RemoteRuns.Dispatcher.remove_pull_request_sandbox/1`).

  The orchestrator's task that waits on the run is told its end
  (`SymphonyElixir.RemoteRuns.HostRun.notify_end/2`): `:decided` for a run that passed, else
  `{:ended, outcome, error}`. A comment GitHub refuses is logged; it does not change the run's end.
  """

  require Logger

  alias SymphonyElixir.GitHub.PullRequest
  alias SymphonyElixir.RemoteRuns.{Dispatcher, HostRun}

  @error_max 1_000

  @doc """
  Applies the end of the pull request's run of `spec` (as kept, `RunSpec.encode/1`), from its
  `run.finished` `payload` (see the moduledoc). The comment goes through `gh`, or the stand-in the
  application's `:pull_request_run_gh_runner` names (`SymphonyElixir.GitHub.PullRequest.run_gh/2`'s
  `gh_runner`): tests never reach GitHub.
  """
  @spec apply_end(map(), map()) :: :ok
  def apply_end(%{run_id: run_id, subject: %{type: "pull_request"} = subject} = spec, payload) do
    outcome = field(payload, :outcome)
    error = field(payload, :error)
    url = pull_request_url(subject)

    body = comment(run_id, outcome, field(payload, :head), error)

    comment_on(url, run_id, body)

    with {:error, reason} <- Dispatcher.remove_pull_request_sandbox(spec) do
      Logger.warning("The sandbox of run #{run_id} was not removed reason=#{inspect(reason)}")
    end

    HostRun.notify_end(run_id, if(outcome == "passed", do: :decided, else: HostRun.convert_run_finished_to_run_end(payload)))
  end

  defp comment_on(nil, run_id, _body), do: Logger.warning("Run #{run_id}'s pull request has no address Symphony can read; its end is not commented on")

  defp comment_on(url, run_id, body) do
    with {:error, reason} <- PullRequest.reply_to_comment(url, %{}, body, github_opts()) do
      Logger.warning("Symphony could not comment on pull request #{url} at the end of run #{run_id} reason=#{inspect(reason)}")
    end
  end

  defp github_opts, do: [gh_runner: Application.get_env(:symphony_elixir, :pull_request_run_gh_runner)]

  @doc """
  The address of a pull request's page from its subject: `repository` as `gh` names it (`owner/name`,
  or `host/owner/name` with a host's nested groups between them), and `number`; nil for a
  repository that names no owner.
  """
  @spec pull_request_url(map()) :: String.t() | nil
  def pull_request_url(%{repository: repository, number: number}) do
    case String.split(repository, "/", trim: true) do
      [owner, name] -> "https://github.com/#{owner}/#{name}/pull/#{number}"
      [host | [_owner, _name | _groups] = path] -> "https://#{host}/#{Enum.join(path, "/")}/pull/#{number}"
      _no_owner -> nil
    end
  end

  defp comment(run_id, "passed", head, _error), do: "Symphony's run `#{run_id}` on this pull request passed#{head_words(head)}."

  defp comment(run_id, outcome, head, error) do
    "Symphony's run `#{run_id}` on this pull request ended #{outcome || "without an outcome"}#{head_words(head)}." <> error_words(error)
  end

  defp head_words(head) when is_binary(head), do: ", leaving its head at `#{String.slice(head, 0, 12)}`"
  defp head_words(_none), do: ""

  defp error_words(error) when is_binary(error) and error != "", do: "\n\n" <> String.slice(error, 0, @error_max)
  defp error_words(_none), do: ""

  defp field(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
end
