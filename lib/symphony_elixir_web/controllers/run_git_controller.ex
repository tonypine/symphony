defmodule SymphonyElixirWeb.RunGitController do
  @moduledoc """
  The Run API's git endpoint, `/api/v1/runs/:run_id/git/*path`: a runner clones and pushes over
  smart HTTP with its run token (`SymphonyElixirWeb.Plugs.RunCredential`), served and guarded by
  `SymphonyElixir.RemoteRuns.GitEndpoint`. The body is git's, read raw: the endpoint's parsers pass
  git's content types through unread.
  """

  use Phoenix.Controller, formats: []

  alias Plug.Conn
  alias SymphonyElixir.RemoteRuns.GitEndpoint

  @spec serve(Conn.t(), map()) :: Conn.t()
  def serve(conn, %{"path" => path}), do: GitEndpoint.serve(conn, conn.assigns.run_id, path)
end
