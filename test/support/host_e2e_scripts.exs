defmodule SymphonyElixir.TestSupport.HostE2eScripts do
  @moduledoc """
  The scripted model's scripts of the host end-to-end jobs (`scripts/ci/host-e2e/*.json`,
  `scripted_model.py`), read as the replies they hold: one list of replies, or a script per session,
  whose replies are taken in the order the sessions are listed.
  """

  @doc "Every reply of `script` (a file name under `scripts/ci/host-e2e`)."
  @spec replies(String.t()) :: [[map()]]
  def replies(script) do
    case Path.expand("../../scripts/ci/host-e2e/" <> script, __DIR__) |> File.read!() |> Jason.decode!() do
      %{"sessions" => sessions} -> Enum.flat_map(sessions, & &1["replies"])
      replies -> replies
    end
  end
end
