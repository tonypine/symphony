defmodule SymphonyElixir.Infrastructure.Drivers.None do
  @moduledoc """
  The driver of a provider with no API (Owned, section 3.1 of the design): a machine the person
  booted and enrolled. There is nothing to check, so its check always answers ok.
  """

  @behaviour SymphonyElixir.Infrastructure.Drivers.Driver

  @impl true
  def check(_input), do: {:ok, %{}}

  @impl true
  def sizes, do: {:error, :not_yet}

  @impl true
  def resources(_host), do: {:error, :not_yet}

  @impl true
  def user_data(_host), do: {:error, :not_yet}
end
