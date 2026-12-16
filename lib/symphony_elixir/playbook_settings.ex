defmodule SymphonyElixir.PlaybookSettings do
  @moduledoc """
  Checks `auto_review.playbooks`, wherever it is set (`symphony.yml` or a repository's
  `WORKFLOW.md`).

  The server a QA pass starts beside the app is a product of the repository's manifest
  (`app.needs`). A playbook's `dev_server` and `live` keys, its earlier descriptions, are refused
  here: `SymphonyElixir.Config.Migration.DevServerMove` takes them off when a file loads.
  """

  @moved_keys ~w(dev_server live)

  @doc """
  Refuses the removed `dev_server` and `live` of any playbook, naming the key. A playbook that is
  not a map is left to the caller.
  """
  @spec validate(term()) :: :ok | {:error, String.t()}
  def validate(playbooks) when is_map(playbooks) do
    playbooks
    |> Enum.sort_by(fn {kind, _playbook} -> to_string(kind) end)
    |> Enum.find_value(:ok, fn
      {kind, playbook} when is_map(playbook) -> moved_key_error("auto_review.playbooks.#{kind}", playbook)
      _other -> nil
    end)
  end

  def validate(_playbooks), do: :ok

  defp moved_key_error(path, playbook) do
    names = Enum.map(Map.keys(playbook), &to_string/1)

    with key when is_binary(key) <- Enum.find(@moved_keys, &(&1 in names)) do
      {:error, "#{path}.#{key} is gone: the server a QA pass starts is a product of the repo manifest (app.needs)"}
    end
  end
end
