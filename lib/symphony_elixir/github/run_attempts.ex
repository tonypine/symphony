defmodule SymphonyElixir.GitHub.RunAttempts do
  @moduledoc """
  The attempts of a GitHub Actions workflow run. A run that is run again keeps its id and starts a new
  attempt, with its own jobs, logs and conclusion, and the run itself then reads as its latest attempt
  only: a failure that a rerun passed over is found in the earlier attempt alone.

  `SymphonyElixir.GitHub.CiRuns` lists them and `SymphonyElixir.GitHub.CiLog` chooses among them. Both
  pass `get`, which reads a path under the repository from GitHub's REST API, decoded.
  """

  alias SymphonyElixir.GitHub.CiRefusal

  @max_read 5

  @typedoc "Reads a path under the repository, such as `actions/runs/7/attempts/1`."
  @type get :: (String.t() -> {:ok, map()} | {:error, term()})

  @typedoc "One attempt; `unread` says why GitHub did not give it."
  @type attempt :: %{
          required(:attempt) => pos_integer(),
          optional(:status) => String.t() | nil,
          optional(:conclusion) => String.t() | nil,
          optional(:started_at) => String.t() | nil,
          optional(:updated_at) => String.t() | nil,
          optional(:unread) => String.t()
        }

  @doc "How many attempts `run` (as GitHub's REST API gives it) has."
  @spec count(map()) :: pos_integer()
  def count(%{"run_attempt" => latest}) when is_integer(latest) and latest > 0, do: latest
  def count(_run), do: 1

  @doc "The most attempts `read/2` reads, the newest ones."
  @spec max_read() :: pos_integer()
  def max_read, do: @max_read

  @doc "The attempts of `run`, the latest first, at most `max_read/0`. The latest is `run` itself, so a run with one asks GitHub nothing."
  @spec read(map(), get()) :: [attempt()]
  def read(run, get) do
    latest = count(run)
    for number <- latest..max(latest - @max_read + 1, 1)//-1, do: read_one(run, number, get)
  end

  @doc "The latest attempt of `run`, which is what `run` itself says."
  @spec latest(map()) :: attempt()
  def latest(run), do: fields(run, count(run))

  @doc "Attempt `number` of `run`."
  @spec read_one(map(), pos_integer(), get()) :: attempt()
  def read_one(run, number, get) do
    if number == count(run) do
      latest(run)
    else
      case get.("actions/runs/#{run["id"]}/attempts/#{number}") do
        {:ok, attempt} -> fields(attempt, number)
        {:error, reason} -> %{attempt: number, unread: CiRefusal.sentence(reason)}
      end
    end
  end

  defp fields(attempt, number) do
    %{
      attempt: number,
      status: attempt["status"],
      conclusion: attempt["conclusion"],
      started_at: attempt["run_started_at"],
      updated_at: attempt["updated_at"]
    }
  end
end
