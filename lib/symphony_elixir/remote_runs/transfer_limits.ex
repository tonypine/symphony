defmodule SymphonyElixir.RemoteRuns.TransferLimits do
  @moduledoc """
  What every transfer between a host and Symphony stays under, so that each one passes when the host
  reaches Symphony through a Cloudflare tunnel: Cloudflare refuses a request body over 100 MB (413),
  and ends a request whose answer hasn't started within 100 seconds (524). Every transfer is held
  under both, whatever the address, so a switch of address never breaks a run.

  | Transfer | Way | Size | Wait for the answer |
  | --- | --- | --- | --- |
  | Command stream (`GET /agent/commands`) | Symphony → host | events | a keep-alive every 15 s |
  | Agent reports, acks, enrolment (`/agent/*` JSON) | host → Symphony | under Plug.Parsers' 8 MB | answered at once |
  | Agent binary, runner tarball (`/agent/binary`, `/agent/runner`) | Symphony → host | any: a response | sent from disk at once |
  | Run reports, artifacts and transcripts (`POST /run-api/:run_id/reports`) | runner → Symphony | ≤ `body_max_bytes/0`: an artifact is at most `artifact_max_bytes/0`, and a large one goes compressed (`SymphonyElixir.RemoteRuns.ArtifactCompression`) | answered once received: a runner waits `answer_wait_ms/0` for a large one |
  | Ledger tool's attached files (`POST /run-api/:run_id/tools/ticket_record`) | runner → Symphony | ≤ `body_max_bytes/0`, checked by the runner first | as a forwarded tool |
  | Forwarded tools (`POST /run-api/:run_id/tools/:name`) | runner → Symphony | small | ≤ `response_wait_ms/0`, then `202` and the call is waited for again (`GET /run-api/:run_id/tool_calls/:id`) |
  | The Conductor's answers on waivers (`POST /run-api/:run_id/waiver_answers`) | runner → Symphony | small | as a forwarded tool |
  | Pictures of a base's Gallery (`/run-api/:run_id/gallery_base_pictures/:key`) | runner → Symphony | ≤ `body_max_bytes/0`: a larger tar goes in pieces (`SymphonyElixir.Runner.GalleryBasePictures`), and is at most `SymphonyElixir.RemoteRuns.GalleryBasePictures.max_bytes/0` whole | answered once received, or joined |
  | The same, read | Symphony → runner | any: a response | sent from disk at once |
  | Questions, open checks | runner → Symphony | small | answered at once |
  | Git fetch (`git-upload-pack`) | runner → Symphony | wants and haves, ≤ 32 MB | git's progress and `uploadpack.keepAlive` (5 s) |
  | Git push (`git-receive-pack`) | runner → Symphony | ≤ `body_max_bytes/0`: a larger push goes in parts (`SymphonyElixir.Runner.Git.push_branch/4`) | an empty side-band packet every `keep_alive_ms/0` while GitHub takes it |

  A run reporting to Symphony's LAN listener never goes through Cloudflare, but keeps the same limits.
  """

  alias SymphonyElixir.Config

  # Cloudflare's limit on a request body, and the most Symphony asks of one, with room for headers.
  @request_max_bytes 100_000_000
  @body_max_bytes 95_000_000
  # A report's envelope around its artifact's base64 (`SymphonyElixirWeb.Plugs.RawBodyReader`).
  @envelope_bytes 2_000_000
  @answer_wait_ms 100_000
  @response_wait_ms 60_000
  @keep_alive_ms 20_000

  @doc "Cloudflare's limit on a request body."
  @spec request_max_bytes() :: pos_integer()
  def request_max_bytes, do: @request_max_bytes

  @doc "The most one request from a host or a runner carries: under `request_max_bytes/0`; a test sets less."
  @spec body_max_bytes() :: pos_integer()
  def body_max_bytes, do: Application.get_env(:symphony_elixir, :transfer_body_max_bytes, @body_max_bytes)

  @doc "The room a report's envelope takes beside its artifact's base64."
  @spec envelope_bytes() :: pos_integer()
  def envelope_bytes, do: @envelope_bytes

  @doc """
  The largest artifact a remote run keeps: `configured` (`ledger.artifact_max_bytes`), but never more
  than one whose report, its bytes as base64 with the envelope, fits `body_max_bytes/0`.
  """
  @spec artifact_max_bytes(pos_integer()) :: pos_integer()
  def artifact_max_bytes(configured \\ Config.artifact_max_bytes()), do: min(configured, div((@body_max_bytes - @envelope_bytes - 4) * 3, 4))

  @doc "How long the sender of a large body waits for its answer: as long as Cloudflare does, since one sent again meanwhile slows the first."
  @spec answer_wait_ms() :: pos_integer()
  def answer_wait_ms, do: @answer_wait_ms

  @doc "How long Symphony holds a request before it answers that the work goes on: well under Cloudflare's 100 s."
  @spec response_wait_ms() :: pos_integer()
  def response_wait_ms, do: Application.get_env(:symphony_elixir, :run_api_response_wait_ms, @response_wait_ms)

  @doc "How often a long answer sends something while it waits."
  @spec keep_alive_ms() :: pos_integer()
  def keep_alive_ms, do: Application.get_env(:symphony_elixir, :run_api_keep_alive_ms, @keep_alive_ms)
end
