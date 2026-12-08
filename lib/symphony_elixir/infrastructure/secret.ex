defmodule SymphonyElixir.Infrastructure.Secret do
  @moduledoc """
  The secret store's index (table `secrets`): a secret's `kind` (`provider_credential`,
  `enrolment_token`, `application_secret`, `opentofu_state`), what it belongs to (`owner_id`, an
  account or a host) or its `name` (an application secret's, `<repository>/<NAME>`), and for an
  enrolment token when it expires (`expires_at`) and when it was used (`used_at`), and when the
  service it is for refused it (`refused_at`, the image pull credential's: ghcr refused it), until it
  is put again. The value lives
  only in the encrypted store (`SymphonyElixir.Infrastructure.Secrets.Store`).
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_secrets

  @impl true
  def prefix, do: "sec"

  @impl true
  def fields, do: ~w(kind owner_id name expires_at used_at refused_at)a

  @impl true
  def append_only?, do: false
end
