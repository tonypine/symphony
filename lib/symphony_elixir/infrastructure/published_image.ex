defmodule SymphonyElixir.Infrastructure.PublishedImage do
  @moduledoc """
  Whether the registry holds an `image` (a name without a tag) for a `commit` (table `published_images`;
  `SymphonyElixir.Infrastructure.PublishedImages`): `published`, and `checked_at`, when it was asked last. An image for a commit does
  not change, so one that was found is never asked for again.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_published_images

  @impl true
  def prefix, do: "pim"

  @impl true
  def fields, do: ~w(image commit published checked_at)a

  @impl true
  def append_only?, do: false
end
