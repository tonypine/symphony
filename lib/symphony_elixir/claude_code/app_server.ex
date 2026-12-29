defmodule SymphonyElixir.ClaudeCode.AppServer do
  @moduledoc false

  @behaviour SymphonyElixir.AgentBehaviour

  require Logger
  alias SymphonyElixir.AgentCaches
  alias SymphonyElixir.{AgentEnv, AgentMcp, AgentPython, AgentSandboxConfig, Config, McpServer, PathSafety, SSH}
  alias SymphonyElixir.{AgentPriority, AgentProcesses}
  alias SymphonyElixir.{AgentProviders, Infrastructure}
  alias SymphonyElixir.ClaudeCode.{AppLaunchHook, GitHubCliHook, GuidanceHook, McpConfig, SavedOutputHook}
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Config.Schema.Execution
  alias SymphonyElixir.Harnesses.{EventStream, ToolSession}
  alias SymphonyElixir.OpenRouter.Models, as: OpenRouterModels
  alias SymphonyElixir.PhaseSteps.Transcript
  alias SymphonyElixir.ProjectGuidePrompt
  alias SymphonyElixir.PromptBuilder
  alias SymphonyElixir.Secret
  alias SymphonyElixir.SharedSkills
  alias SymphonyElixir.UsageLimit

  @agent_runtime_env AgentEnv.runtime_marker_name()
  @agent_runtime_env_value AgentEnv.runtime_marker_value()
  @settings_dir_prefix "symphony-claude-settings-"
  @port_line_bytes 1_048_576
  @symphony_mcp_server SymphonyElixir.McpServer.server_name()
  @harness "claude"
  @mcp_log_files_scanned 5
  # Grace window after a terminal `result`/`turn_completed`/`turn_failed` event
  # during which the loop keeps reading late bookkeeping output while the
  # Claude CLI shuts down. If the OS process never exits (e.g. a lingering tool
  # subprocess keeps it alive) we finalize the turn from the captured result
  # once the grace expires so the caller is not stuck waiting for the port
  # `exit_status`.
  @denied_commands ["Bash(gh:*)", "Bash(ghe:*)", "Bash(git push:*)", "Bash(git remote add:*)", "Bash(git remote set-url:*)"]
  @file_edit_tools ["Edit", "Write", "NotebookEdit"]

  @type session :: %{
          workspace: Path.t(),
          metadata: map(),
          worker_host: String.t() | nil,
          settings_path: Path.t(),
          mcp_config_path: Path.t(),
          plugin_dir: Path.t(),
          mcp_session: McpServer.session() | nil,
          mcp_remote_socket_path: Path.t() | nil,
          mcp_remote_shim_path: Path.t() | nil,
          run_profile: SymphonyElixir.Config.Runs.Run.t() | nil,
          extra_env: %{optional(String.t()) => String.t()},
          endpoint_env: %{optional(String.t()) => String.t()},
          credential_variables: [String.t()],
          builtin_tools: boolean()
        }

  # --- AgentBehaviour callbacks ---

  @spec start_session(Path.t(), keyword()) :: {:ok, session()} | {:error, term()}
  def start_session(workspace, opts \\ []) do
    worker_host = Keyword.get(opts, :worker_host)
    run_profile = Keyword.get(opts, :run_profile)
    settings = opts |> settings_from_opts() |> Config.launch_settings(run_profile, "claude")

    with :ok <- check_provider(run_profile, worker_host),
         {:ok, run_profile} <- check_model_capabilities(run_profile, settings),
         {:ok, expanded_workspace} <- validate_workspace_cwd(workspace, worker_host, settings, Keyword.get(opts, :sandbox)),
         {:ok, mcp_session, remote_socket_path, remote_shim_path} <-
           start_mcp_session(expanded_workspace, worker_host, opts),
         {:ok, session} <-
           create_session(
             expanded_workspace,
             worker_host,
             settings,
             mcp_session,
             {remote_socket_path, remote_shim_path},
             Keyword.take(opts, [:read_only, :unlocked_paths, :sandbox, :builtin_tools, :take_guidance])
           ) do
      # Every turn of the session starts Claude with the profile chosen at dispatch, and with
      # the caller's `:extra_env` (a QA pass's own `CLAUDE_CODE_TMPDIR`) on the local host.
      # A `builtin_tools: false` session is a turn that answers from its prompt (a Conductor turn at a
      # junction): Claude starts with Symphony's own tools only, without its built-in tools or any
      # skill, so no turn pays for their listings. `:credential_variables` names the variables of
      # this host's environment the CLI gets past the stripped environment: a remote run's runner
      # names the model's credential its spec names, read when the CLI starts, so its value is
      # never held in the session.
      {:ok,
       Map.merge(session, %{
         run_profile: run_profile,
         extra_env: Map.merge(agent_python_env(worker_host, opts), Keyword.get(opts, :extra_env, %{})),
         endpoint_env: endpoint_env(settings, run_profile),
         credential_variables: Keyword.get(opts, :credential_variables, []),
         builtin_tools: Keyword.get(opts, :builtin_tools, true)
       })}
    end
  end

  @spec run_turn(session(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run_turn(%{workspace: workspace, worker_host: worker_host} = session, prompt, issue, opts) do
    on_message = Keyword.get(opts, :on_message, fn _msg -> :ok end)
    settings = opts |> settings_from_opts() |> Config.launch_settings(Map.get(session, :run_profile), "claude")
    command = settings.execution.command
    turn_timeout_ms = settings.execution.turn_timeout_ms
    command_timeout_ms = settings.execution.command_timeout_ms

    # Claude writes MCP server logs on the host it runs on.
    mcp_log_workspace = if is_nil(worker_host), do: workspace

    read_opts = [
      issue: issue,
      mcp_log_workspace: mcp_log_workspace,
      provider: session |> Map.get(:run_profile) |> run_profile_provider(),
      parse: &parse_event/1,
      after_line: &check_symphony_mcp_server/2,
      label: "Claude",
      # The run the turn belongs to, which the Conductor may interrupt to steer it now.
      run_id: Keyword.get(opts, :run_id)
    ]

    # `claude -p` starts a new conversation each turn unless told which one to resume.
    session =
      session
      |> Map.put(:resume_session_id, Keyword.get(opts, :resume_session_id))
      |> Map.put(:run_id, Keyword.get(opts, :run_id))

    with {:ok, prompt} <- ProjectGuidePrompt.append_to_prompt(prompt, workspace, settings, :claude),
         {:ok, port, prompt_cleanup_paths} <- start_port(workspace, command, prompt, worker_host, session) do
      try do
        port |> EventStream.read(on_message, turn_timeout_ms, command_timeout_ms, read_opts) |> named_exit()
      after
        EventStream.close(port)
        remove_local_prompt_files(prompt_cleanup_paths)
      end
    end
  end

  @spec stop_session(session()) :: :ok
  def stop_session(%{worker_host: nil} = session) do
    remove_local_runtime_files(runtime_file_paths(session))
    McpServer.stop_session(Map.get(session, :mcp_session))
  end

  def stop_session(%{worker_host: worker_host} = session) when is_binary(worker_host) do
    remove_remote_runtime_files(
      worker_host,
      runtime_file_paths(session),
      Map.get(session, :mcp_remote_socket_path),
      Map.get(session, :mcp_remote_shim_path)
    )

    McpServer.stop_session(Map.get(session, :mcp_session))
  end

  def stop_session(_session), do: :ok

  # --- Sandbox settings ---

  @doc false
  @spec build_sandbox_settings(Execution.NetworkAccess.t(), [String.t()], [String.t()], [String.t()], [String.t()]) ::
          map()
  def build_sandbox_settings(
        %Execution.NetworkAccess{mode: mode} = network_access,
        allow_read \\ [],
        allow_write \\ [],
        deny_write \\ [],
        unlocked \\ []
      ) do
    filesystem = AgentSandboxConfig.claude_filesystem_settings(allow_read, allow_write, deny_write, unlocked)

    base =
      %{
        "sandbox" => %{
          "enabled" => true,
          "failIfUnavailable" => true,
          "allowUnsandboxedCommands" => false,
          "filesystem" => filesystem
        }
      }

    # `allowLocalBinding: true` permits bind/listen on 127.0.0.0/8 only.
    # Mix 1.19+ `Mix.Sync.PubSub` opens an ephemeral loopback socket on every
    # mix subcommand; outbound allowlist and credential deny-reads are unaffected.
    case mode do
      "block" ->
        put_in(base, ["sandbox", "network"], %{
          "allowedDomains" => [],
          "allowManagedDomainsOnly" => true,
          "allowLocalBinding" => true
        })

      "allowlist" ->
        effective_domains = effective_allowed_domains(network_access)

        put_in(base, ["sandbox", "network"], %{
          "allowedDomains" => effective_domains,
          "allowManagedDomainsOnly" => true,
          "allowLocalBinding" => true
        })

      "open" ->
        put_in(base, ["sandbox", "network"], %{
          "allowLocalBinding" => true
        })
    end
  end

  # The `settings.json` a Claude session starts with: the sandbox, and the permission rules that
  # deny pushing, the `gh` CLI, the file tools on the write-protected paths the sandbox keeps from the
  # shell and on Symphony's own secrets, and reading what the shell's `denyRead` refuses (on the Mac,
  # the same list, less `allow_read_paths`). A session the host's sandbox bounds
  # (`sandbox: :host_provided`) keeps only the cloud-synced folders' read rules. A read-only session
  # (`read_only: true` in `start_session/2`) also gets no file-editing tool and can't write its
  # working directory from the shell. `unlocked_paths` are the protected paths a person's decision
  # unlocked for this run (`SymphonyElixir.PathUnlock`): neither the sandbox nor the file tools deny them.
  @doc false
  @spec build_claude_settings(Execution.NetworkAccess.t(), [String.t()], [String.t()], [String.t()], keyword()) :: map()
  def build_claude_settings(network_access, allow_read_paths, allow_write_paths, deny_write_paths \\ [], opts \\ []) do
    unlocked_paths = Keyword.get(opts, :unlocked_paths, [])

    settings =
      network_access
      |> build_sandbox_settings(allow_read_paths, allow_write_paths, deny_write_paths, unlocked_paths)
      |> Map.put("permissions", %{
        "deny" => @denied_commands ++ file_tool_deny_rules(allow_read_paths, deny_write_paths, unlocked_paths, Keyword.get(opts, :sandbox))
      })

    if Keyword.get(opts, :read_only, false) do
      settings
      |> update_in(["permissions", "deny"], &(&1 ++ @file_edit_tools))
      |> update_in(["sandbox", "filesystem", "denyWrite"], &(&1 ++ ["."]))
    else
      settings
    end
  end

  defp file_tool_deny_rules(allow_read_paths, deny_write_paths, unlocked_paths, sandbox) do
    edit_rules = AgentSandboxConfig.claude_edit_deny_rules(deny_write_paths, unlocked_paths)
    Enum.uniq(edit_rules ++ file_tool_read_rules(allow_read_paths, sandbox) ++ AgentSandboxConfig.claude_state_secret_deny_rules())
  end

  defp file_tool_read_rules(allow_read_paths, :host_provided), do: AgentSandboxConfig.claude_cloud_read_deny_rules(allow_read_paths)
  defp file_tool_read_rules(allow_read_paths, _sandbox), do: AgentSandboxConfig.claude_read_deny_rules(allow_read_paths)

  defp build_mcp_config(mcp_session, {socket_path, shim_path}, settings, sandbox) do
    declared_servers =
      settings
      |> AgentMcp.declared_servers("claude")
      |> Map.new(fn {name, server} -> {name, AgentMcp.claude_server_config(server)} end)

    with {:ok, inherited_servers} <- McpConfig.inherited_servers(settings, host_claude_json_path(), sandbox) do
      {:ok,
       %{
         "mcpServers" =>
           %{
             @symphony_mcp_server => AgentMcp.symphony_claude_config(mcp_session, socket_path, shim_path)
           }
           |> Map.merge(inherited_servers)
           |> Map.merge(declared_servers)
       }}
    end
  end

  # --- Event parsing ---

  @typep parsed_event ::
           {:session_started, String.t()}
           | {:tool_use, String.t()}
           | {:tool_use, String.t(), map()}
           | {:tool_result, String.t()}
           | {:tool_result, String.t(), :failed}
           | {:agent_text, String.t()}
           | {:notification, String.t()}
           | {:turn_completed, map()}
           | {:token_usage_delta, map()}
           | {:turn_failed, String.t()}
           | {:answer_cut, String.t()}
           | {:rate_limited, %{retry_after_seconds: nil | non_neg_integer(), message: String.t()}, String.t()}
           | {:usage_limited, usage_limit_info()}
           | {:api_unreachable, api_unreachable_info()}
           | {:usage_window, String.t(), usage_window()}
           | {:rate_limit_info, map()}
           | {:tool_progress, String.t() | nil}
           | {:background_command_started, String.t()}
           | {:background_command_ended, String.t()}
           | {:malformed, String.t()}

  @typedoc """
  A usage-limit hit: a plan window (five-hour or weekly) is used up. A `rate_limit_event` is the
  Claude subscription's (`provider: "anthropic"`); one read from the result text is the run's own
  provider's, which `SymphonyElixir.Harnesses.EventStream` puts in for the placeholder here.
  """
  @type usage_limit_info :: %{
          provider: String.t(),
          window: String.t() | nil,
          scope: String.t() | :all,
          resets_at: DateTime.t() | nil,
          utilization: number() | nil,
          overage: String.t() | boolean() | nil,
          source: :rate_limit_event | :result_text
        }

  @typedoc """
  A turn Claude ended because it could not reach the model API (a DNS failure, a refused or
  dropped connection): `error` is the code it named, such as `ENOTFOUND`. The orchestrator holds
  the provider's runs on it as on a usage limit (see `SymphonyElixir.UsageLimit`). A turn that
  ended because the agent could not sign in carries `cause: :sign_in`, and `error` is the
  provider's message.
  """
  @type api_unreachable_info :: %{
          optional(:cause) => :sign_in,
          provider: String.t(),
          window: nil,
          scope: :all,
          resets_at: nil,
          utilization: nil,
          source: :api_unreachable,
          error: String.t()
        }

  @typedoc "The latest reset time and utilization Claude reported for one usage window."
  @type usage_window :: %{
          window: String.t(),
          status: String.t(),
          resets_at: DateTime.t() | nil,
          utilization: number() | nil
        }

  @doc false
  @spec parse_event(String.t()) :: parsed_event | {:multi, [parsed_event]}
  def parse_event(line) when is_binary(line) do
    case Jason.decode(line) do
      {:ok, event} -> parse_decoded_event(event, line)
      {:error, _reason} -> {:malformed, line}
    end
  end

  # Claude emits many `system` events (init, compact notices, hook output, …).
  # Only `init` marks session start; mapping the rest to :session_started
  # floods the transcript with duplicate "session started" entries.
  defp parse_decoded_event(%{"type" => "system", "subtype" => "init", "session_id" => session_id}, _line),
    do: {:session_started, session_id}

  # A command the agent runs in the background is a `local_bash` task: `task_started` when it starts
  # and `task_notification` when it ends, however it ended. `EventStream` waits on it (TP-1570).
  defp parse_decoded_event(%{"type" => "system", "subtype" => "task_started", "task_type" => "local_bash", "task_id" => id}, _line) when is_binary(id),
    do: {:multi, [{:notification, "system task_started"}, {:background_command_started, id}]}

  defp parse_decoded_event(%{"type" => "system", "subtype" => "task_notification", "task_id" => id}, _line) when is_binary(id),
    do: {:multi, [{:notification, "system task_notification"}, {:background_command_ended, id}]}

  defp parse_decoded_event(%{"type" => "system", "subtype" => subtype}, _line) when is_binary(subtype),
    do: {:notification, "system #{subtype}"}

  defp parse_decoded_event(%{"type" => "system"}, _line), do: {:notification, "system event"}

  # An answer cut at the model's output limit (`CLAUDE_CODE_MAX_OUTPUT_TOKENS`) comes as a message whose
  # `error` names it. A subagent's (`parent_tool_use_id`) is not the turn's answer.
  defp parse_decoded_event(%{"type" => "assistant", "error" => "max_output_tokens"} = event, line) do
    said = event |> Map.delete("error") |> parse_decoded_event(line)
    if is_binary(event["parent_tool_use_id"]), do: said, else: {:multi, [{:answer_cut, "max_output_tokens"}, said]}
  end

  defp parse_decoded_event(%{"type" => "assistant", "message" => message}, _line) do
    events = extract_assistant_events(message) ++ extract_assistant_usage_events(message)

    case events do
      [] -> {:notification, "assistant message"}
      [event] -> event
      events -> {:multi, events}
    end
  end

  defp parse_decoded_event(%{"type" => "user", "message" => message}, _line) do
    case extract_tool_result_events(message) do
      [] -> {:notification, "tool_result"}
      [event] -> event
      events -> {:multi, events}
    end
  end

  defp parse_decoded_event(%{"type" => "tool_use", "name" => name}, _line), do: {:tool_use, name}

  defp parse_decoded_event(%{"type" => "tool_progress"} = event, _line), do: {:tool_progress, Map.get(event, "tool_name")}

  defp parse_decoded_event(%{"type" => "rate_limit_event", "rate_limit_info" => info}, _line),
    do: classify_rate_limit_event(info)

  defp parse_decoded_event(%{"type" => "result", "is_error" => true} = event, line) do
    with :error <- resume_not_found(result_error_text(event)),
         :error <- usage_limit_from_result(event) do
      parse_reachable_result(event, line)
    else
      {:ok, info} -> {:usage_limited, info}
      {:resume_not_found, info} -> {:resume_not_found, info}
    end
  end

  defp parse_decoded_event(%{"type" => "result"} = event, line), do: parse_reachable_result(event, line)

  defp parse_decoded_event(_event, line), do: {:malformed, line}

  # When the model API can't be reached, Claude still ends the turn with a `success` result:
  # its text is `API Error: Can't reach the API server … (ENOTFOUND)` and nothing was used.
  defp parse_reachable_result(event, line) do
    with :error <- api_unreachable_from_result(event),
         :error <- sign_in_failed_from_result(event) do
      parse_result_event(event, line)
    else
      {:ok, info} -> {:api_unreachable, info}
    end
  end

  defp parse_result_event(%{"subtype" => "success"} = event, _line),
    do: {:turn_completed, extract_turn_result(event)}

  defp parse_result_event(%{"subtype" => "error"} = event, _line) do
    event
    |> Map.get("error", "unknown error")
    |> classify_error_event()
  end

  defp parse_result_event(_event, line), do: {:malformed, line}

  # A `--resume` of a session Claude Code cannot find ends before its first turn: one
  # `error_during_execution` result naming the session in its `errors`, the same sentence on stderr,
  # and exit 1 (SY-132). The caller may start a new session instead.
  @resume_not_found ~r/No conversation found with session ID: ([A-Za-z0-9_-]+)/

  defp result_error_text(event) do
    errors = event |> Map.get("errors") |> List.wrap() |> Enum.filter(&is_binary/1)
    result = if is_binary(event["result"]), do: [event["result"]], else: []
    Enum.join(errors ++ result, "\n")
  end

  defp resume_not_found(text) do
    case Regex.run(@resume_not_found, text) do
      [message, session_id] -> {:resume_not_found, %{session_id: session_id, message: message}}
      nil -> :error
    end
  end

  # The sentence may come only as a line of the process's own output, with no result line.
  defp named_exit({:error, {:exit_status, _status, %{stderr: output}}} = error) when is_binary(output) do
    case resume_not_found(output) do
      {:resume_not_found, info} -> {:error, {:resume_not_found, info}}
      :error -> error
    end
  end

  defp named_exit(result), do: result

  @allowed_rate_limit_statuses ["allowed", "allowed_warning"]
  @usage_windows ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet"]

  @rate_limit_pattern ~r/rate[\s_-]?limit|429|too many requests/i
  @retry_after_pattern ~r/retry[\s_-]?after[^\d]{0,8}(\d+)|(\d+)\s*seconds?/i

  defp classify_error_event(reason) when is_binary(reason) do
    if Regex.match?(@rate_limit_pattern, reason) do
      info = %{retry_after_seconds: extract_retry_after(reason), message: reason}
      {:rate_limited, info, reason}
    else
      {:turn_failed, reason}
    end
  end

  defp classify_error_event(reason), do: {:turn_failed, reason}

  @doc false
  @spec event_to_update(any()) :: map() | nil
  def event_to_update({:session_started, session_id}) when is_binary(session_id) do
    %{
      event: :session_started,
      timestamp: DateTime.utc_now(),
      session_id: session_id,
      payload: %{session_id: session_id}
    }
  end

  def event_to_update({:notification, message}) when is_binary(message) do
    %{
      event: :notification,
      timestamp: DateTime.utc_now(),
      payload: message
    }
  end

  def event_to_update({:agent_text, text}) when is_binary(text) do
    %{
      event: :agent_text,
      timestamp: DateTime.utc_now(),
      payload: %{
        method: "agent_message_delta",
        params: %{msg: %{content: text}}
      }
    }
  end

  def event_to_update({:tool_use, name}) when is_binary(name) do
    %{
      event: :tool_use,
      timestamp: DateTime.utc_now(),
      payload: %{
        method: "item/tool/call",
        params: %{tool: name}
      }
    }
  end

  # The call's input as the fields its line carries: what it does in short and the file it names.
  def event_to_update({:tool_use, name, input}) when is_binary(name) and is_map(input) do
    %{
      event: :tool_use,
      timestamp: DateTime.utc_now(),
      payload: %{
        method: "item/tool/call",
        params: Map.merge(%{tool: name}, Transcript.tool_fields(name, input))
      }
    }
  end

  def event_to_update({:tool_result, text, :failed}) when is_binary(text) do
    %{
      event: :tool_result,
      timestamp: DateTime.utc_now(),
      payload: %{
        method: "item/tool/result",
        params: %{text: text, failed: true}
      }
    }
  end

  def event_to_update({:tool_result, text}) when is_binary(text) do
    %{
      event: :tool_result,
      timestamp: DateTime.utc_now(),
      payload: %{
        method: "item/tool/result",
        params: %{text: text}
      }
    }
  end

  def event_to_update({:turn_completed, result}) when is_map(result) do
    %{
      event: :turn_completed,
      timestamp: DateTime.utc_now(),
      usage: result,
      usage_series: Map.get(result, :usage_series),
      payload: %{
        method: "turn/completed",
        usage: result
      }
    }
  end

  def event_to_update({:token_usage, cumulative}) when is_map(cumulative) do
    %{
      event: :token_count,
      timestamp: DateTime.utc_now(),
      usage: cumulative,
      usage_series: Map.get(cumulative, :usage_series),
      payload: %{
        method: "token_count",
        usage: cumulative
      }
    }
  end

  def event_to_update({:turn_failed, reason}) when is_binary(reason) do
    %{
      event: :turn_failed,
      timestamp: DateTime.utc_now(),
      reason: reason,
      payload: %{
        method: "turn/failed",
        params: %{error: %{message: reason}}
      }
    }
  end

  def event_to_update({:usage_limited, info}) when is_map(info) do
    %{
      event: :usage_limited,
      timestamp: DateTime.utc_now(),
      usage_limit: info,
      message: EventStream.usage_limit_message(info)
    }
  end

  # Stays a notification on the dashboard; `usage_windows` lets the orchestrator
  # time a later rejection that arrives without a reset time.
  def event_to_update({:usage_window, message, windows}) when is_binary(message) and is_map(windows) do
    %{
      event: :notification,
      timestamp: DateTime.utc_now(),
      payload: message,
      usage_windows: windows
    }
  end

  # A heartbeat only marks the run active: the orchestrator keeps it out of the transcript.
  def event_to_update({:tool_progress, tool_name}) do
    %{
      event: :tool_progress,
      timestamp: DateTime.utc_now(),
      payload: %{tool: tool_name}
    }
  end

  def event_to_update({:rate_limited, info}) when is_map(info) do
    %{
      event: :rate_limited,
      timestamp: DateTime.utc_now(),
      rate_limits: build_throttle_rate_limits(info),
      message: Map.get(info, :message)
    }
  end

  def event_to_update(_), do: nil

  defp build_throttle_rate_limits(info) do
    primary =
      case Map.get(info, :retry_after_seconds) do
        nil -> %{remaining: 0}
        seconds when is_integer(seconds) -> %{remaining: 0, reset_in_seconds: seconds}
      end

    %{limit_id: "claude-throttled", primary: primary}
  end

  defp extract_retry_after(reason) do
    case Regex.run(@retry_after_pattern, reason, capture: :all_but_first) do
      nil ->
        nil

      captures ->
        captures
        |> Enum.find(&(is_binary(&1) and &1 != ""))
        |> case do
          nil -> nil
          digits -> String.to_integer(digits)
        end
    end
  end

  # --- Private helpers ---

  defp settings_from_opts(opts) do
    case Keyword.get(opts, :settings) do
      %Schema{} = settings -> settings
      _settings -> Config.settings!()
    end
  end

  # The agent's own `python3` for a session on this machine that has a shell. In a host's sandbox
  # (`sandbox: :host_provided`) the runner gives it (`SymphonyElixir.Runner.Runtimes`).
  defp agent_python_env(worker_host, opts) do
    if is_nil(worker_host) and Keyword.get(opts, :sandbox) != :host_provided and Keyword.get(opts, :builtin_tools, true),
      do: AgentPython.prepare_session_env(),
      else: %{}
  end

  defp create_session(workspace, worker_host, settings, mcp_session, {remote_socket_path, remote_shim_path}, session_opts) do
    case write_claude_runtime_files(
           workspace,
           worker_host,
           settings,
           mcp_session,
           {remote_socket_path, remote_shim_path},
           session_opts
         ) do
      {:ok, runtime_files} ->
        {:ok,
         %{
           workspace: workspace,
           metadata: %{},
           worker_host: worker_host,
           settings_path: runtime_files.settings_path,
           mcp_config_path: runtime_files.mcp_config_path,
           plugin_dir: runtime_files.plugin_dir,
           mcp_session: mcp_session,
           mcp_remote_socket_path: remote_socket_path,
           mcp_remote_shim_path: remote_shim_path
         }}

      {:error, reason} ->
        cleanup_remote_shim(worker_host, remote_shim_path)
        McpServer.stop_session(mcp_session)
        {:error, reason}
    end
  end

  # A remote run's sandbox is the host's (`sandbox: :host_provided`): its clone is wherever the
  # runner put it, outside any workspace root of Symphony's.
  defp validate_workspace_cwd(workspace, nil, _settings, :host_provided) when is_binary(workspace), do: {:ok, Path.expand(workspace)}
  defp validate_workspace_cwd(workspace, worker_host, settings, _sandbox), do: validate_workspace_cwd(workspace, worker_host, settings)

  defp validate_workspace_cwd(workspace, nil, settings) when is_binary(workspace) do
    expanded_workspace = Path.expand(workspace)
    expanded_root = Path.expand(settings.workspace.root)
    expanded_root_prefix = expanded_root <> "/"

    with {:ok, canonical_workspace} <- PathSafety.canonicalize(expanded_workspace),
         {:ok, canonical_root} <- PathSafety.canonicalize(expanded_root) do
      canonical_root_prefix = canonical_root <> "/"

      cond do
        canonical_workspace == canonical_root ->
          {:error, {:invalid_workspace_cwd, :workspace_root, canonical_workspace}}

        String.starts_with?(canonical_workspace <> "/", canonical_root_prefix) ->
          {:ok, canonical_workspace}

        String.starts_with?(expanded_workspace <> "/", expanded_root_prefix) ->
          {:error, {:invalid_workspace_cwd, :symlink_escape, expanded_workspace, canonical_root}}

        true ->
          {:error, {:invalid_workspace_cwd, :outside_workspace_root, canonical_workspace, canonical_root}}
      end
    else
      {:error, {:path_canonicalize_failed, path, reason}} ->
        {:error, {:invalid_workspace_cwd, :path_unreadable, path, reason}}
    end
  end

  defp validate_workspace_cwd(workspace, worker_host, _settings)
       when is_binary(workspace) and is_binary(worker_host) do
    cond do
      String.trim(workspace) == "" ->
        {:error, {:invalid_workspace_cwd, :empty_remote_workspace, worker_host}}

      String.contains?(workspace, ["\n", "\r", <<0>>]) ->
        {:error, {:invalid_workspace_cwd, :invalid_remote_workspace, worker_host, workspace}}

      true ->
        {:ok, workspace}
    end
  end

  defp start_mcp_session(workspace, worker_host, opts) do
    case ToolSession.start(workspace, worker_host, @harness, opts) do
      {:ok, mcp_session} ->
        case install_remote_shim(mcp_session, worker_host) do
          {:ok, remote_shim_path} ->
            {:ok, mcp_session, Map.get(mcp_session, :remote_socket_path), remote_shim_path}

          {:error, reason} ->
            McpServer.stop_session(mcp_session)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp install_remote_shim(_mcp_session, nil), do: {:ok, nil}

  defp install_remote_shim(%{id: id, shim_path: local_shim_path}, worker_host)
       when is_binary(worker_host) do
    remote_path = remote_shim_path(id)

    case File.read(local_shim_path) do
      {:ok, contents} ->
        command = remote_install_shim_command(remote_path, contents)

        case ssh_module().run(worker_host, command, stderr_to_stdout: true) do
          {:ok, {_output, 0}} ->
            {:ok, remote_path}

          {:ok, {output, status}} ->
            {:error, {:claude_mcp_shim_install_failed, worker_host, status, output}}

          {:error, reason} ->
            {:error, {:claude_mcp_shim_install_failed, worker_host, reason}}
        end

      {:error, reason} ->
        {:error, {:claude_mcp_shim_install_failed, :local_read, local_shim_path, reason}}
    end
  end

  defp remote_shim_path(id) when is_binary(id) do
    Path.join("/tmp", "symphony-mcp-shim-#{id}")
  end

  defp remote_install_shim_command(remote_path, contents) do
    [
      "mkdir -p #{shell_escape(Path.dirname(remote_path))}",
      "printf %s #{shell_escape(contents)} > #{shell_escape(remote_path)}",
      "chmod 0700 #{shell_escape(remote_path)}"
    ]
    |> Enum.join(" && ")
  end

  defp cleanup_remote_shim(nil, _path), do: :ok
  defp cleanup_remote_shim(_worker_host, nil), do: :ok

  defp cleanup_remote_shim(worker_host, path) when is_binary(worker_host) and is_binary(path) do
    case ssh_module().run(worker_host, "rm -f #{shell_escape(path)}", stderr_to_stdout: true) do
      {:ok, {_output, 0}} -> :ok
      _ -> :ok
    end
  end

  defp write_claude_runtime_files(workspace, worker_host, settings, mcp_session, {socket_path, remote_shim_path}, session_opts) do
    network_access = settings.execution.network_access
    allow_read_paths = workspace_sandbox_allow_read_paths(settings)
    allow_write_paths = workspace_sandbox_allow_write_paths(settings) ++ host_allow_write_paths(worker_host)
    effective_shim_path = effective_shim_path(mcp_session, remote_shim_path)
    effective_socket_path = socket_path || mcp_session.socket_path

    deny_write_paths = host_deny_write_paths(settings, workspace, worker_host, Keyword.get(session_opts, :unlocked_paths, []))

    settings_dir = claude_settings_dir(worker_host, mcp_session)

    sandbox = Keyword.get(session_opts, :sandbox)
    {saved_output_hooks, saved_output_files} = build_saved_output_hook(settings_dir, session_opts)

    settings_json =
      network_access
      |> build_claude_settings(allow_read_paths, allow_write_paths, deny_write_paths, session_opts)
      |> Map.put("hooks", Map.merge(AppLaunchHook.settings(settings_dir), GitHubCliHook.settings(settings_dir), fn _event, launch, cli -> launch ++ cli end))
      |> update_in(["hooks"], &(&1 |> Map.merge(saved_output_hooks) |> Map.merge(guidance_hooks(session_opts))))
      |> without_host_sandbox(sandbox)

    settings_path = Path.join(settings_dir, "settings.json")
    mcp_config_path = Path.join(settings_dir, "mcp_config.json")
    plugin_dir = Path.join(settings_dir, "plugin")

    mcp_paths = {effective_socket_path, effective_shim_path}

    with {:ok, mcp_config_json} <- build_mcp_config(mcp_session, mcp_paths, settings, sandbox),
         json_runtime_files = [
           {settings_path, settings_json},
           {mcp_config_path, mcp_config_json}
         ],
         {:ok, encoded_json_files} <- encode_runtime_files(json_runtime_files),
         # SKILL.md bodies are markdown, not JSON, so they bypass the JSON encoder and are written
         # verbatim alongside the encoded settings files.
         runtime_files =
           encoded_json_files ++
             AppLaunchHook.files(settings_dir) ++
             GitHubCliHook.files(settings_dir, mcp_session.tool_names) ++
             saved_output_files ++ SharedSkills.claude_plugin_files(plugin_dir),
         :ok <- write_runtime_files(settings_dir, runtime_files, worker_host) do
      {:ok, %{settings_path: settings_path, mcp_config_path: mcp_config_path, plugin_dir: plugin_dir}}
    end
  end

  # Only a session something may have guidance for asks for it.
  defp guidance_hooks(session_opts), do: if(Keyword.get(session_opts, :take_guidance), do: GuidanceHook.settings(@symphony_mcp_server), else: %{})

  # In a host's sandbox the session reads its own folder, and with no built-in tool it reads no file at all.
  defp build_saved_output_hook(settings_dir, session_opts) do
    if Keyword.get(session_opts, :sandbox) != :host_provided and Keyword.get(session_opts, :builtin_tools, true),
      do: {SavedOutputHook.settings(settings_dir), SavedOutputHook.files(settings_dir)},
      else: {%{}, []}
  end

  # The Mac's sandbox settings are Claude's own (Seatbelt); a sandbox the host provides already
  # bounds the session, and Claude's would fail to start in it.
  defp without_host_sandbox(settings_json, :host_provided), do: Map.delete(settings_json, "sandbox")
  defp without_host_sandbox(settings_json, _sandbox), do: settings_json

  defp host_claude_json_path do
    home = System.get_env("HOME") || System.user_home!()
    Path.join(home, ".claude.json")
  end

  defp workspace_sandbox_allow_read_paths(%Schema{workspace: %{sandbox: %{allow_read_paths: paths}}}) when is_list(paths),
    do: paths

  defp workspace_sandbox_allow_read_paths(_settings), do: []

  defp workspace_sandbox_allow_write_paths(%Schema{workspace: %{sandbox: %{allow_write_paths: paths}}}) when is_list(paths),
    do: paths

  defp workspace_sandbox_allow_write_paths(_settings), do: []

  # A local agent keeps its Hex, `elixir_make` and PLT caches in Symphony's folder (see
  # `SymphonyElixir.AgentCaches`); an SSH worker keeps its own.
  defp host_allow_write_paths(nil), do: AgentCaches.write_paths()

  defp host_allow_write_paths(_worker_host), do: []

  # The real files behind symlinked skills (`.agents/skills/pull -> ../../priv/skills/pull`), the
  # rest of a folder one path of which a grant unlocks (`.github`), and the config, hooks and
  # attributes in the workspace's git dirs: Claude Code lets a worktree's session write the shared
  # repo's `.git` and protects only part of it. An SSH worker's
  # workspace isn't on this host, so it keeps the plain deny list.
  defp host_deny_write_paths(settings, workspace, nil, unlocked_paths) when is_binary(workspace) do
    link_targets = for path <- AgentSandboxConfig.workspace_deny_write_paths(workspace, unlocked_paths), do: "./" <> path
    git_dirs = settings |> Schema.runtime_workspace_write_roots(workspace) |> Enum.filter(&File.dir?/1)

    link_targets ++ AgentSandboxConfig.git_metadata_deny_write_paths(git_dirs)
  end

  defp host_deny_write_paths(_settings, _workspace, _worker_host, _unlocked_paths), do: []

  defp claude_settings_dir(nil, %{id: id}) when is_binary(id) do
    Path.join(System.tmp_dir!(), "#{@settings_dir_prefix}#{id}")
  end

  defp claude_settings_dir(worker_host, %{id: id}) when is_binary(worker_host) and is_binary(id) do
    Path.join("/tmp", "#{@settings_dir_prefix}#{id}")
  end

  defp effective_shim_path(_mcp_session, remote_shim_path) when is_binary(remote_shim_path),
    do: remote_shim_path

  defp effective_shim_path(%{shim_path: shim_path}, _remote), do: shim_path

  defp encode_settings_json(sandbox_json) do
    encoder = Application.get_env(:symphony_elixir, :claude_settings_json_encoder, &Jason.encode/2)

    case encoder.(sandbox_json, pretty: true) do
      {:ok, json} -> {:ok, json}
      {:error, reason} -> {:error, {:claude_settings_encode_failed, reason}}
    end
  end

  defp encode_runtime_files(runtime_files) do
    runtime_files
    |> Enum.reduce_while({:ok, []}, fn {path, contents}, {:ok, encoded} ->
      case encode_settings_json(contents) do
        {:ok, json} -> {:cont, {:ok, [{path, json} | encoded]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, encoded} -> {:ok, Enum.reverse(encoded)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp write_runtime_files(settings_dir, encoded_runtime_files, nil) do
    with :ok <- mkdir_claude_dir(settings_dir) do
      write_local_runtime_files(encoded_runtime_files)
    end
  end

  defp write_runtime_files(settings_dir, encoded_runtime_files, worker_host) when is_binary(worker_host) do
    command = remote_write_runtime_files_command(settings_dir, encoded_runtime_files)

    case ssh_module().run(worker_host, command, stderr_to_stdout: true) do
      {:ok, {_output, 0}} ->
        :ok

      {:ok, {output, status}} ->
        {:error, {:claude_settings_write_failed, :remote, worker_host, status, output}}

      {:error, reason} ->
        {:error, {:claude_settings_write_failed, :remote, worker_host, reason}}
    end
  end

  defp mkdir_claude_dir(settings_dir) do
    case File.mkdir(settings_dir) do
      :ok ->
        case File.chmod(settings_dir, 0o700) do
          :ok -> :ok
          {:error, reason} -> {:error, {:claude_settings_write_failed, :chmod, settings_dir, reason}}
        end

      {:error, reason} ->
        {:error, {:claude_settings_write_failed, :mkdir, settings_dir, reason}}
    end
  end

  defp write_local_runtime_files(encoded_runtime_files) do
    Enum.reduce_while(encoded_runtime_files, :ok, fn {path, json}, :ok ->
      case write_local_runtime_file(path, json) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp write_local_runtime_file(settings_path, contents) do
    # Binary write (not File.open + IO.write) so UTF-8 SKILL.md bodies are written verbatim rather
    # than transcoded to latin1. `:exclusive` keeps the create-only guarantee for the runtime files.
    with :ok <- File.mkdir_p(Path.dirname(settings_path)),
         :ok <- File.write(settings_path, contents, [:exclusive]) do
      case File.chmod(settings_path, 0o600) do
        :ok -> :ok
        {:error, reason} -> {:error, {:claude_settings_write_failed, :chmod, settings_path, reason}}
      end
    else
      {:error, reason} ->
        {:error, {:claude_settings_write_failed, :write, settings_path, reason}}
    end
  end

  # The part of a prompt that is the same for every ticket (`PromptBuilder.split/1`) goes to
  # `claude` as a system prompt file beside the message's. `claude` caches its system prompt apart
  # from the conversation, and with its per-machine sections (the workspace path, the memory paths)
  # moved out of it, the next ticket's session reads that text from the cache instead of paying
  # for it again. A resumed session keeps the system prompt its first turn recorded.
  defp start_port(workspace, command, prompt, nil, session) do
    {system, message} = PromptBuilder.split(prompt)

    with {:ok, provider_env} <- provider_env(Map.get(session, :run_profile)),
         {:ok, {executable, command_args}} <- local_command(workspace, command),
         {:ok, prompt_path, system_paths} <- write_local_prompt_file(workspace, message, system) do
      base_args = command_args ++ claude_settings_args(session) ++ ["--exclude-dynamic-system-prompt-sections"] ++ Enum.flat_map(system_paths, &["--append-system-prompt-file", &1])
      args = base_args ++ claude_stream_json_args(base_args) ++ run_profile_args(session) ++ resume_args(session)

      env =
        cli_env()
        |> Map.merge(Map.get(session, :extra_env, %{}))
        |> Map.merge(Map.get(session, :endpoint_env, %{}))
        |> Map.merge(provider_env)
        |> Map.merge(claude_token_env(Map.get(session, :run_profile)))
        |> Map.merge(credentials_env(session))

      case open_local_prompt_port(executable, args, prompt_path, workspace, env) do
        {:ok, port, priority} ->
          :ok = AgentProcesses.track(port, workspace: workspace)
          :ok = AgentPriority.log_started(port, command, Map.get(session, :run_id), priority)
          {:ok, port, system_paths ++ [prompt_path]}

        {:error, reason} ->
          remove_local_prompt_files(system_paths ++ [prompt_path])
          {:error, reason}
      end
    end
  end

  # A remote worker takes the prompt as one text on its standard input.
  defp start_port(workspace, command, prompt, worker_host, session) do
    with {:ok, command_words} <- command_words(command),
         {:ok, prompt_path, []} <- write_local_prompt_file(workspace, PromptBuilder.join(prompt), nil) do
      reverse_forwards = mcp_reverse_forwards(session)

      case ssh_module().start_port(
             worker_host,
             remote_launch_command(workspace, command_words, session),
             line: @port_line_bytes,
             env: AgentEnv.build(),
             reverse_forwards: reverse_forwards,
             stdin_path: prompt_path
           ) do
        {:ok, port} ->
          :ok = AgentProcesses.track(port, workspace: workspace)
          {:ok, port, [prompt_path]}

        {:error, reason} ->
          remove_local_prompt_files([prompt_path])
          {:error, reason}
      end
    end
  end

  # `claude -p` holds a background command still running after the turn's result, and goes on with
  # the conversation when it ends, but stops it after 10 minutes by default. Symphony's own wait
  # (`EventStream.background_wait_ms/0`) bounds it instead, so the CLI's ceiling sits a minute past
  # it (TP-1570).
  @background_wait_ceiling_env "CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS"

  # A run never forks itself. A fork is a copy of the session with its whole context, on the same
  # model, so each of its calls reads that context again: three forks of a 258K-token session cost
  # 38.5M tokens on TP-1729, 63% of the ticket. `CLAUDE_CODE_FORK_SUBAGENT=0` takes the fork out of
  # what the Agent tool offers; a sub-agent started from a brief stays.
  @fork_env "CLAUDE_CODE_FORK_SUBAGENT"
  @fork_off "0"

  # A run never reads the operator's personal auto-memory (`~/.claude/projects/<repo>/memory/`):
  # the CLI keys it by the git repository, so every workspace cloned from a repository the operator
  # works in would load the operator's own notes. User, project and local settings, with the
  # CLAUDE.md files they bring, are already off (`--setting-sources ""`); Symphony gives the
  # project's own instructions in the prompt (`SymphonyElixir.ProjectGuides`).
  @auto_memory_env "CLAUDE_CODE_DISABLE_AUTO_MEMORY"
  @auto_memory_off "1"

  defp background_wait_ceiling_ms, do: Integer.to_string(EventStream.background_wait_ms() + 60_000)

  # What every `claude` run gets, on this host and on a worker: the background wait's ceiling,
  # forks off and auto-memory off.
  defp cli_env, do: %{@background_wait_ceiling_env => background_wait_ceiling_ms(), @fork_env => @fork_off, @auto_memory_env => @auto_memory_off}

  defp cli_env_assignments,
    do: "#{@background_wait_ceiling_env}=#{background_wait_ceiling_ms()} #{@fork_env}=#{@fork_off} #{@auto_memory_env}=#{@auto_memory_off}"

  # The session's credential variables with a value in this host's environment, read now.
  defp credentials_env(session) do
    for name <- Map.get(session, :credential_variables, []), value = System.get_env(name), value not in [nil, ""], into: %{}, do: {name, value}
  end

  defp open_local_prompt_port(executable, args, prompt_path, workspace, env) do
    case System.find_executable("sh") do
      nil ->
        {:error, :shell_not_found}

      shell ->
        # `Port.open/2` unsets a variable whose value is empty, so the shell sets those itself.
        empty_exports = for {name, ""} <- env, do: "export #{name}=; "

        shell_args =
          [
            "-c",
            Enum.join(empty_exports) <> "prompt_file=$1; shift; exec \"$@\" < \"$prompt_file\"",
            "symphony-claude-prompt",
            prompt_path,
            executable
            | args
          ]

        {port_executable, port_args, priority} = AgentPriority.command(shell, Enum.map(shell_args, &String.to_charlist/1))

        port =
          Port.open(
            {:spawn_executable, port_executable},
            [
              :binary,
              :exit_status,
              :stderr_to_stdout,
              line: @port_line_bytes,
              args: port_args,
              cd: String.to_charlist(workspace),
              env: AgentEnv.build_with(AgentCaches.env() |> Map.merge(AgentEnv.gradle_env(workspace)) |> Map.merge(env))
            ]
          )

        {:ok, port, priority}
    end
  rescue
    exception ->
      {:error, {:agent_command_start_failed, Exception.message(exception)}}
  end

  defp local_command(workspace, command) do
    with {:ok, [program | args]} <- command_words(command),
         {:ok, executable} <- executable_path(workspace, program) do
      {:ok, {executable, args}}
    end
  end

  defp command_words(command) when is_binary(command) do
    case String.trim(command) do
      "" ->
        {:error, :empty_agent_command}

      trimmed ->
        try do
          {:ok, OptionParser.split(trimmed)}
        rescue
          exception ->
            {:error, {:invalid_agent_command, Exception.message(exception)}}
        end
    end
  end

  defp executable_path(workspace, program) do
    cond do
      String.contains?(program, "/") ->
        path =
          case Path.type(program) do
            :absolute -> program
            _relative -> Path.expand(program, workspace)
          end

        if File.exists?(path), do: {:ok, path}, else: {:error, {:agent_command_not_found, program}}

      executable = System.find_executable(program) ->
        {:ok, executable}

      true ->
        {:error, {:agent_command_not_found, program}}
    end
  end

  defp remote_write_runtime_files_command(settings_dir, encoded_runtime_files) do
    write_commands =
      Enum.flat_map(encoded_runtime_files, fn {path, json} ->
        [
          "mkdir -p #{shell_escape(Path.dirname(path))}",
          "printf %s #{shell_escape(json)} > #{shell_escape(path)}",
          "chmod 0600 #{shell_escape(path)}"
        ]
      end)

    [
      "umask 077",
      "mkdir #{shell_escape(settings_dir)}",
      "chmod 0700 #{shell_escape(settings_dir)}"
      | write_commands
    ]
    |> Enum.join(" && ")
  end

  defp remote_remove_runtime_files_command(file_paths, socket_path, shim_path) do
    runtime_dirs =
      file_paths
      |> Enum.map(&Path.dirname/1)
      |> Enum.uniq()

    file_paths
    |> Enum.map(fn path -> "rm -f #{shell_escape(path)}" end)
    |> Kernel.++([
      remote_path_cleanup_command(socket_path),
      remote_path_cleanup_command(shim_path)
    ])
    # `rm -rf` (not `rmdir`) so the nested `plugin/` skills tree is removed with the settings dir.
    |> Kernel.++(Enum.map(runtime_dirs, fn dir -> "rm -rf #{shell_escape(dir)} 2>/dev/null || true" end))
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" && ")
  end

  defp remote_path_cleanup_command(path) when is_binary(path) and path != "" do
    "rm -f #{shell_escape(path)}"
  end

  defp remote_path_cleanup_command(_path), do: nil

  defp claude_settings_args(%{settings_path: settings_path, mcp_config_path: mcp_config_path, builtin_tools: false})
       when is_binary(settings_path) and is_binary(mcp_config_path) do
    ["--setting-sources", "", "--settings", settings_path, "--mcp-config", mcp_config_path, "--strict-mcp-config"] ++
      ["--tools", "", "--disable-slash-commands"]
  end

  defp claude_settings_args(%{settings_path: settings_path, mcp_config_path: mcp_config_path, plugin_dir: plugin_dir})
       when is_binary(settings_path) and is_binary(mcp_config_path) and is_binary(plugin_dir) do
    [
      "--setting-sources",
      "",
      "--settings",
      settings_path,
      "--mcp-config",
      mcp_config_path,
      "--strict-mcp-config",
      # Session-only plugin carrying the Symphony shared skills (commit/pull); discovered
      # without writing SKILL.md files into the workspace worktree.
      "--plugin-dir",
      plugin_dir
    ]
  end

  defp claude_settings_args(_session), do: []

  defp claude_stream_json_args(args) do
    verbose_args = if "--verbose" in args, do: [], else: ["--verbose"]
    verbose_args ++ ["--output-format", "stream-json", "--print"]
  end

  # A provider whose key reaches `claude` through the subprocess env only starts locally: an SSH
  # worker does not get that env. Config rejects such a provider with `workers.ssh_hosts`; this
  # guards direct callers.
  defp check_provider(nil, _worker_host), do: :ok

  defp check_provider(%{provider: provider} = profile, worker_host) when is_binary(worker_host) do
    if AgentProviders.api_key_env(provider),
      do: {:error, {:provider_remote_worker_unsupported, provider, worker_host}},
      else: check_provider(profile, nil)
  end

  defp check_provider(profile, _worker_host) do
    with {:ok, _env} <- provider_env(profile), do: :ok
  end

  # Symphony runs need tool use, so an OpenRouter model whose catalog entry lacks `tools` fails
  # the run before `claude` starts. `--effort` is dropped for a model without `reasoning`. When
  # the catalog cannot be read, or does not list the model, the run starts anyway: an OpenRouter
  # outage must not block work, and `symphony check` already rejects unknown ids.
  defp check_model_capabilities(%{provider: "openrouter", model: model} = profile, settings) when is_binary(model) do
    kind = Map.get(profile, :kind)

    case OpenRouterModels.lookup(model) do
      {:ok, %{tools: false}} ->
        Logger.error(
          "OpenRouter run cannot start: model #{model} does not support tools run_kind=#{kind}; " <>
            "set #{Config.run_key(settings, kind, :model)} to a model that lists tools"
        )

        {:error, {:openrouter_model_unsupported, model, kind, :tools}}

      {:ok, %{reasoning: false}} ->
        {:ok, drop_unsupported_effort(profile)}

      {:ok, _capabilities} ->
        {:ok, profile}

      {:error, :unknown_model} ->
        Logger.warning("OpenRouter does not list model #{model}; starting anyway run_kind=#{kind}")
        {:ok, profile}

      {:error, {:unavailable, reason}} ->
        Logger.warning("Could not check OpenRouter model #{model}: #{OpenRouterModels.format_reason(reason)}; starting anyway run_kind=#{kind}")
        {:ok, profile}
    end
  end

  defp check_model_capabilities(profile, _settings), do: {:ok, profile}

  defp drop_unsupported_effort(%{model: model, effort: effort} = profile) when is_binary(effort) do
    warned_key = {__MODULE__, :effort_dropped, model}

    unless :persistent_term.get(warned_key, false) do
      :persistent_term.put(warned_key, true)
      Logger.warning("OpenRouter model #{model} does not support reasoning; starting its runs without --effort #{effort}")
    end

    %{profile | effort: nil}
  end

  defp drop_unsupported_effort(profile), do: profile

  # The env that points `claude` at the run's provider and models, read at each launch so the
  # key never sits in the session. The small model serves claude's background calls (titles,
  # summaries) on every provider. A provider other than Anthropic's own also gets its endpoint
  # and key, and every model id `claude` can pick by itself (subagents, the alias defaults)
  # points at the run's model, since that provider does not know Anthropic's ids.
  defp provider_env(nil), do: {:ok, %{}}

  defp provider_env(profile) do
    provider = Map.get(profile, :provider)
    small_model = small_model_env(Map.get(profile, :small_model))

    case AgentProviders.claude_base_url(provider) do
      nil -> {:ok, small_model}
      base_url -> provider_env(profile, provider, base_url, small_model)
    end
  end

  defp provider_env(profile, provider, base_url, small_model) do
    case Config.provider_api_key(provider) do
      nil ->
        kind = Map.get(profile, :kind)
        env = AgentProviders.api_key_env(provider)
        Logger.error("#{AgentProviders.display_name(provider)} run cannot start: #{env} is not set run_kind=#{kind}")
        {:error, {:missing_provider_env, env, kind}}

      api_key ->
        model = Map.get(profile, :model)

        {:ok,
         Map.merge(small_model, %{
           "ANTHROPIC_BASE_URL" => base_url,
           "ANTHROPIC_AUTH_TOKEN" => Secret.unwrap(api_key),
           "ANTHROPIC_API_KEY" => "",
           "CLAUDE_CODE_SUBAGENT_MODEL" => model,
           "ANTHROPIC_DEFAULT_SONNET_MODEL" => model,
           "ANTHROPIC_DEFAULT_OPUS_MODEL" => model
         })}
    end
  end

  # The endpoint a run on Anthropic's own provider reaches it at (`execution.providers.anthropic.base_url`,
  # a gateway or a stand-in model): `ANTHROPIC_BASE_URL`, with the run's own sign-in. A run on another
  # provider gets that provider's endpoint from `provider_env/1`, which wins.
  defp endpoint_env(settings, run_profile) do
    provider = if is_map(run_profile), do: Map.get(run_profile, :provider)

    case provider in [nil, "anthropic"] && Execution.base_url(settings.execution, "anthropic") do
      url when is_binary(url) -> %{"ANTHROPIC_BASE_URL" => url}
      _none -> %{}
    end
  end

  # A run on Anthropic's own provider signs in with the token stored in Symphony (Connect Claude), as
  # a run on a host does, never with this machine's own Claude Code login.
  defp claude_token_env(profile) do
    provider = if is_map(profile), do: Map.get(profile, :provider)

    with nil <- AgentProviders.claude_base_url(provider),
         {:ok, token} <- Infrastructure.claude_token() do
      %{Infrastructure.claude_credential_name() => token}
    else
      _other_provider_or_none -> %{}
    end
  end

  defp small_model_env(nil), do: %{}
  defp small_model_env(model), do: %{"ANTHROPIC_DEFAULT_HAIKU_MODEL" => model, "ANTHROPIC_SMALL_FAST_MODEL" => model}

  defp run_profile_args(%{run_profile: %{} = profile}) do
    flag_args("--model", Map.get(profile, :model)) ++ flag_args("--effort", Map.get(profile, :effort))
  end

  defp run_profile_args(_session), do: []

  defp resume_args(session), do: flag_args("--resume", Map.get(session, :resume_session_id))

  defp flag_args(_flag, nil), do: []
  defp flag_args(flag, value), do: [flag, value]

  defp remote_launch_command(workspace, command_words, session) do
    command =
      (command_words ++ claude_settings_args(session))
      |> then(&(&1 ++ claude_stream_json_args(&1) ++ run_profile_args(session) ++ resume_args(session)))
      |> Enum.map_join(" ", &shell_escape/1)

    [
      "umask 077",
      "prompt_dir=$(mktemp -d \"${TMPDIR:-/tmp}/symphony-claude-prompt.XXXXXX\")",
      "prompt_file=\"$prompt_dir/prompt\"",
      "cleanup_prompt() { status=$?; rm -f \"$prompt_file\"; rmdir \"$prompt_dir\" 2>/dev/null || true; exit \"$status\"; }",
      "trap cleanup_prompt EXIT INT TERM",
      "cat > \"$prompt_file\"",
      "chmod 0600 \"$prompt_file\"",
      "cd #{shell_escape(workspace)}",
      "#{@agent_runtime_env}=#{@agent_runtime_env_value} #{cli_env_assignments()} #{command} < \"$prompt_file\""
    ]
    |> Enum.join(" && ")
  end

  defp write_local_prompt_file(workspace, prompt, system) when is_binary(prompt) do
    with {:ok, temp_root} <- prompt_temp_root(workspace),
         {:ok, prompt_dir} <- create_prompt_dir(temp_root),
         prompt_path <- Path.join(prompt_dir, "prompt"),
         :ok <- File.write(prompt_path, prompt, [:write, :exclusive]),
         :ok <- File.chmod(prompt_path, 0o600),
         {:ok, system_paths} <- write_local_system_file(prompt_dir, system) do
      {:ok, prompt_path, system_paths}
    else
      {:error, reason} -> {:error, {:claude_prompt_write_failed, reason}}
    end
  end

  defp write_local_system_file(_prompt_dir, nil), do: {:ok, []}

  defp write_local_system_file(prompt_dir, system) do
    system_path = Path.join(prompt_dir, "system")

    with :ok <- File.write(system_path, system, [:write, :exclusive]),
         :ok <- File.chmod(system_path, 0o600),
         do: {:ok, [system_path]}
  end

  defp create_prompt_dir(temp_root, attempts_remaining \\ 10)

  defp create_prompt_dir(_temp_root, 0), do: {:error, :eexist}

  defp create_prompt_dir(temp_root, attempts_remaining) do
    prompt_dir =
      Path.join(
        temp_root,
        "symphony-claude-prompt-#{System.unique_integer([:positive, :monotonic])}-#{random_suffix()}"
      )

    case File.mkdir(prompt_dir) do
      :ok ->
        case File.chmod(prompt_dir, 0o700) do
          :ok ->
            {:ok, prompt_dir}

          {:error, reason} ->
            # Without 0700 the dir is world-traversable under default umask;
            # remove it so chmod failure doesn't leave a permissive directory.
            _ = File.rmdir(prompt_dir)
            {:error, {:chmod, reason}}
        end

      {:error, :eexist} ->
        create_prompt_dir(temp_root, attempts_remaining - 1)

      {:error, reason} ->
        {:error, {:mkdir, reason}}
    end
  end

  defp random_suffix do
    4
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  defp prompt_temp_root(workspace) do
    with {:ok, canonical_workspace} <- PathSafety.canonicalize(workspace),
         {:ok, canonical_temp_root} <- PathSafety.canonicalize(System.tmp_dir!()) do
      if inside_path?(canonical_temp_root, canonical_workspace) do
        {:error, :prompt_temp_root_inside_workspace}
      else
        {:ok, canonical_temp_root}
      end
    end
  end

  defp inside_path?(path, parent) do
    path == parent or String.starts_with?(path, parent <> "/")
  end

  defp runtime_file_paths(session) do
    session
    |> Map.take([:settings_path, :mcp_config_path])
    |> Map.values()
    |> Enum.filter(&is_binary/1)
  end

  defp remove_local_runtime_files(file_paths) when is_list(file_paths) do
    Enum.each(file_paths, fn path ->
      case File.rm(path) do
        :ok -> :ok
        {:error, :enoent} -> :ok
        {:error, reason} -> Logger.warning("Claude settings cleanup failed path=#{path} reason=#{inspect(reason)}")
      end
    end)

    # `File.rm_rf` (not `rmdir`) so the nested `plugin/` skills tree is removed along with the
    # per-session settings dir. Only Symphony-owned settings dirs are removed, so a path that
    # sits directly in a shared dir such as TMPDIR never takes its siblings with it.
    file_paths
    |> Enum.map(&Path.dirname/1)
    |> Enum.uniq()
    |> Enum.filter(&String.starts_with?(Path.basename(&1), @settings_dir_prefix))
    |> Enum.each(fn dir -> _ = File.rm_rf(dir) end)

    :ok
  end

  defp remove_local_prompt_files(file_paths) when is_list(file_paths) do
    Enum.each(file_paths, fn path ->
      _ = File.rm(path)
      _ = File.rmdir(Path.dirname(path))
    end)

    :ok
  end

  defp remove_remote_runtime_files(worker_host, file_paths, socket_path, shim_path) do
    command = remote_remove_runtime_files_command(file_paths, socket_path, shim_path)

    case ssh_module().run(worker_host, command, stderr_to_stdout: true) do
      {:ok, {_output, 0}} ->
        :ok

      {:ok, {output, status}} ->
        Logger.warning("Claude settings cleanup failed worker_host=#{worker_host} paths=#{inspect(file_paths)} status=#{status} output=#{inspect(output)}")

      {:error, reason} ->
        Logger.warning("Claude settings cleanup failed worker_host=#{worker_host} paths=#{inspect(file_paths)} reason=#{inspect(reason)}")
    end

    :ok
  end

  defp shell_escape(value) when is_binary(value) do
    "'" <> String.replace(value, "'", "'\"'\"'") <> "'"
  end

  defp mcp_reverse_forwards(%{mcp_session: %{socket_path: local_socket}, mcp_remote_socket_path: remote_socket})
       when is_binary(local_socket) and is_binary(remote_socket) do
    [{remote_socket, local_socket}]
  end

  defp mcp_reverse_forwards(_session), do: []

  defp ssh_module do
    Application.get_env(:symphony_elixir, :claude_code_ssh_module, SSH)
  end

  defp check_symphony_mcp_server(line, %{mcp_servers_checked: false} = acc) do
    # Only `init` lists the session's MCP servers; other `system` events (hooks,
    # status) can arrive first and must not be read as "no servers".
    case Jason.decode(line) do
      {:ok, %{"type" => "system", "subtype" => "init"} = event} ->
        acc = %{acc | mcp_servers_checked: true}

        # The turn goes on without the Symphony tools; the log records why the server didn't start.
        unless mcp_server_available?(event, @symphony_mcp_server), do: log_symphony_mcp_start_failure(event, acc)
        acc

      _not_system_event ->
        acc
    end
  end

  defp check_symphony_mcp_server(_line, acc), do: acc

  defp log_symphony_mcp_start_failure(event, acc) do
    session_id = Map.get(event, "session_id")

    Logger.error(
      "Claude Symphony MCP server failed to start #{issue_log_context(acc.issue)} session_id=#{inspect(session_id)} " <>
        "advertised_mcp_servers=#{inspect(advertised_mcp_servers(event))} " <>
        "stderr=#{inspect(symphony_mcp_stderr(acc.mcp_log_workspace, session_id))}"
    )
  end

  # Claude logs each MCP server connection, with the server's stderr, under its
  # cache dir in a folder named after the session's cwd, one file per start.
  defp symphony_mcp_stderr(workspace, session_id) when is_binary(workspace) and is_binary(session_id) do
    log_dir =
      Path.join([
        claude_cache_root(),
        String.replace(workspace, ~r/[^A-Za-z0-9]/, "-"),
        "mcp-logs-#{@symphony_mcp_server}"
      ])

    errors =
      case File.ls(log_dir) do
        {:ok, files} ->
          files
          |> Enum.sort(:desc)
          |> Enum.take(@mcp_log_files_scanned)
          |> Enum.flat_map(&mcp_log_errors(Path.join(log_dir, &1), session_id))

        {:error, _reason} ->
          []
      end

    case Enum.uniq(errors) do
      [] -> "unavailable"
      errors -> Enum.join(errors, "\n")
    end
  end

  defp symphony_mcp_stderr(_workspace, _session_id), do: "unavailable"

  defp mcp_log_errors(path, session_id) do
    case File.read(path) do
      {:ok, contents} ->
        contents
        |> String.split("\n", trim: true)
        |> Enum.flat_map(&mcp_log_line_error(&1, session_id))

      {:error, _reason} ->
        []
    end
  end

  defp mcp_log_line_error(line, session_id) do
    case Jason.decode(line) do
      {:ok, %{"sessionId" => ^session_id, "error" => error}} when is_binary(error) -> [error]
      _other -> []
    end
  end

  defp claude_cache_root do
    Application.get_env(:symphony_elixir, :claude_cache_root) ||
      default_claude_cache_root(:os.type(), System.get_env("XDG_CACHE_HOME"))
  end

  @doc false
  @spec default_claude_cache_root({atom(), atom()}, String.t() | nil) :: Path.t()
  def default_claude_cache_root({:unix, :darwin}, _xdg_cache_home) do
    Path.join([System.user_home!(), "Library", "Caches", "claude-cli-nodejs"])
  end

  def default_claude_cache_root(_os_type, xdg_cache_home) when is_binary(xdg_cache_home) and xdg_cache_home != "" do
    Path.join(xdg_cache_home, "claude-cli-nodejs")
  end

  def default_claude_cache_root(_os_type, _xdg_cache_home) do
    Path.join([System.user_home!(), ".cache", "claude-cli-nodejs"])
  end

  defp mcp_server_available?(%{"mcp_servers" => servers}, required_server) do
    servers
    |> mcp_server_entries()
    |> Enum.any?(&mcp_server_entry_available?(&1, required_server))
  end

  defp mcp_server_available?(_event, _required_server), do: false

  defp mcp_server_entries(servers) when is_list(servers), do: servers
  defp mcp_server_entries(servers) when is_map(servers), do: Map.to_list(servers)
  defp mcp_server_entries(_servers), do: []

  defp mcp_server_entry_available?(server, required_server) when is_binary(server),
    do: server == required_server

  defp mcp_server_entry_available?({name, status}, required_server) when is_binary(name) do
    name == required_server and mcp_server_status_available?(status)
  end

  defp mcp_server_entry_available?(%{} = server, required_server) do
    server_name = mcp_server_entry_name(server)
    server_name == required_server and mcp_server_status_available?(server)
  end

  defp mcp_server_entry_available?(_server, _required_server), do: false

  defp mcp_server_entry_name(server) when is_map(server) do
    Map.get(server, "name") ||
      Map.get(server, :name) ||
      Map.get(server, "id") ||
      Map.get(server, :id) ||
      Map.get(server, "server") ||
      Map.get(server, :server)
  end

  defp mcp_server_status_available?(%{} = server) do
    server
    |> Map.get("status", Map.get(server, :status))
    |> mcp_server_status_available?()
  end

  defp mcp_server_status_available?(status) when is_binary(status) do
    normalized_status =
      status
      |> String.trim()
      |> String.downcase()

    normalized_status not in ["failed", "error", "disabled", "disconnected", "unavailable"]
  end

  defp mcp_server_status_available?(_status), do: true

  defp advertised_mcp_servers(%{"mcp_servers" => servers}) do
    case mcp_server_entries(servers) do
      [] -> "none"
      entries -> Enum.map_join(entries, ", ", &format_mcp_server_entry/1)
    end
  end

  defp advertised_mcp_servers(_event), do: "none"

  defp format_mcp_server_entry(server) when is_binary(server), do: server
  defp format_mcp_server_entry({name, status}), do: "#{name}=#{inspect(status)}"

  defp format_mcp_server_entry(%{} = server) do
    name = mcp_server_entry_name(server) || inspect(server)
    status = Map.get(server, "status", Map.get(server, :status))

    if is_nil(status) do
      to_string(name)
    else
      "#{name}=#{status}"
    end
  end

  defp format_mcp_server_entry(server), do: inspect(server)

  defp effective_allowed_domains(%Execution.NetworkAccess{
         allowed_domains: extra,
         denied_domains: denied
       }) do
    denied_set = MapSet.new(denied)

    (Schema.claude_built_in_network_allowed_domains() ++ extra)
    |> Enum.reject(&MapSet.member?(denied_set, &1))
    |> Enum.uniq()
  end

  defp extract_assistant_events(%{"content" => content}) when is_list(content) do
    Enum.flat_map(content, &assistant_block_event/1)
  end

  defp extract_assistant_events(_), do: []

  # The message's id goes with its usage: Claude repeats a message's usage on the line of each of
  # its content blocks, and `EventStream` counts a message once by that id.
  defp extract_assistant_usage_events(%{"usage" => usage} = message) when is_map(usage) do
    uncached_input = token_count(usage, "input_tokens", 0)
    output = token_count(usage, "output_tokens", 0)
    cached = token_count(usage, "cache_read_input_tokens", 0)
    cache_creation = token_count(usage, "cache_creation_input_tokens", 0)

    if uncached_input + output + cached + cache_creation > 0 do
      delta = %{
        input_tokens: uncached_input + cached + cache_creation,
        uncached_input_tokens: uncached_input,
        cached_input_tokens: cached,
        cache_creation_input_tokens: cache_creation,
        output_tokens: output
      }

      [{:token_usage_delta, put_message_id(delta, Map.get(message, "id"))}]
    else
      []
    end
  end

  defp extract_assistant_usage_events(_), do: []

  defp put_message_id(delta, id) when is_binary(id) and id != "", do: Map.put(delta, :message_id, id)
  defp put_message_id(delta, _id), do: delta

  defp assistant_block_event(%{"type" => "text", "text" => text}) when is_binary(text),
    do: [{:agent_text, text}]

  # A call's input goes with it, so the run's live lines say what the call does and name its file.
  defp assistant_block_event(%{"type" => "tool_use", "name" => name, "input" => input}) when is_binary(name) and is_map(input),
    do: [{:tool_use, name, input}]

  defp assistant_block_event(%{"type" => "tool_use", "name" => name}) when is_binary(name),
    do: [{:tool_use, name}]

  defp assistant_block_event(_), do: []

  defp extract_tool_result_events(%{"content" => content}) when is_list(content) do
    Enum.flat_map(content, &tool_result_block_event/1)
  end

  defp extract_tool_result_events(_), do: []

  # A result whose tool failed says so (`is_error`), so the live lines draw it as a failure.
  defp tool_result_block_event(%{"type" => "tool_result"} = block) do
    case {tool_result_text(block), Map.get(block, "is_error")} do
      {nil, _error} -> []
      {text, true} -> [{:tool_result, text, :failed}]
      {text, _ok} -> [{:tool_result, text}]
    end
  end

  defp tool_result_block_event(_), do: []

  defp tool_result_text(%{"content" => content}) when is_binary(content), do: content

  defp tool_result_text(%{"content" => content}) when is_list(content) do
    content
    |> Enum.flat_map(&tool_result_chunk/1)
    |> case do
      [] -> nil
      chunks -> Enum.join(chunks, "\n")
    end
  end

  defp tool_result_text(_), do: nil

  defp tool_result_chunk(%{"type" => "text", "text" => text}) when is_binary(text), do: [text]

  defp tool_result_chunk(%{"type" => "tool_reference", "tool_name" => name}) when is_binary(name),
    do: [name]

  defp tool_result_chunk(_), do: []

  defp classify_rate_limit_event(info) when is_map(info) do
    rate_limit_type = Map.get(info, "rateLimitType", "rate_limit")
    status = Map.get(info, "status", "unknown")
    utilization = Map.get(info, "utilization")

    message =
      case utilization do
        u when is_number(u) ->
          percent = round(u * 100)
          "rate_limit #{rate_limit_type} #{status} (#{percent}% utilization)"

        _ ->
          "rate_limit #{rate_limit_type} #{status}"
      end

    cond do
      status in @allowed_rate_limit_statuses and rate_limit_type in @usage_windows ->
        {:usage_window, message, %{window: rate_limit_type, status: status, resets_at: epoch_to_datetime(Map.get(info, "resetsAt")), utilization: number_or_nil(utilization)}}

      status in @allowed_rate_limit_statuses ->
        {:notification, message}

      rate_limit_type in @usage_windows and not using_overage?(info) ->
        usage_limit = usage_limit_from_rate_limit_info(info, rate_limit_type, utilization)
        {:multi, [{:rate_limit_info, info}, {:usage_limited, usage_limit}]}

      true ->
        {:multi, [{:rate_limit_info, info}, {:rate_limited, %{retry_after_seconds: nil, message: message}, message}]}
    end
  end

  defp classify_rate_limit_event(_), do: {:notification, "rate_limit event"}

  defp usage_limit_from_rate_limit_info(info, window, utilization) do
    %{
      provider: "anthropic",
      window: window,
      scope: UsageLimit.scope_for_window(window),
      resets_at: epoch_to_datetime(Map.get(info, "resetsAt")),
      utilization: number_or_nil(utilization),
      overage: Map.get(info, "overageStatus"),
      source: :rate_limit_event
    }
  end

  # With overage on, Claude keeps serving the request on extra usage, so the
  # window being spent is not a stop.
  defp using_overage?(info), do: Map.get(info, "isUsingOverage") == true or Map.get(info, "overageStatus") == "allowed"

  defp epoch_to_datetime(seconds) when is_integer(seconds) and seconds > 0 do
    case DateTime.from_unix(seconds) do
      {:ok, datetime} -> datetime
      {:error, _reason} -> nil
    end
  end

  defp epoch_to_datetime(_seconds), do: nil

  defp number_or_nil(value) when is_number(value), do: value
  defp number_or_nil(_value), do: nil

  # Older CLIs end the run with `Claude AI usage limit reached|<epoch>`; newer ones
  # with `You've hit your limit · resets 3pm (Europe/Paris)`. A provider behind the harness's
  # endpoint (OpenCode Go) answers with its own words: `OpenCode Go usage limit reached (weekly,
  # resets in 15h 11m)`, its window and the time left until its reset.
  @usage_limit_relative_pattern ~r/usage limit reached\s*\(\s*(?:([a-z0-9][a-z0-9 _-]*?)\s*,\s*)?resets in\s+([^)]+?)\s*\)/i
  @usage_limit_epoch_pattern ~r/usage limit reached(?:\|(\d+))?/i
  @usage_limit_text_pattern ~r/hit your\b[^·\n]*?\blimit(?:\s*·\s*resets\s+(.+?)\s*\(([^)]+)\))?/iu

  defp usage_limit_from_result(event) do
    text = Enum.find(["result", "error"], &is_binary(Map.get(event, &1)))
    text = text && Map.get(event, text)

    cond do
      not is_binary(text) ->
        :error

      captures = Regex.run(@usage_limit_relative_pattern, text, capture: :all_but_first) ->
        {:ok, relative_usage_limit(captures, DateTime.utc_now())}

      captures = Regex.run(@usage_limit_epoch_pattern, text, capture: :all_but_first) ->
        {:ok, result_usage_limit(epoch_capture_to_datetime(captures))}

      captures = Regex.run(@usage_limit_text_pattern, text, capture: :all_but_first) ->
        {:ok, result_usage_limit(reset_text_to_datetime(captures, DateTime.utc_now()))}

      true ->
        :error
    end
  end

  # Only a failure to reach the API: an HTTP error the API returned (a 400, a 429, a 500) is
  # not an outage, and holding every run on it could hold them forever.
  @api_unreachable_pattern ~r/can't reach the api server|connection error|fetch failed|socket hang up|getaddrinfo|\b(?:ENOTFOUND|EAI_AGAIN|ECONNREFUSED|ECONNRESET|ETIMEDOUT|ENETUNREACH|EHOSTUNREACH|ENETDOWN)\b/iu
  @api_error_code_pattern ~r/\b(E[A-Z_]{3,})\b/

  defp api_unreachable_from_result(event) do
    text = Enum.find_value(["result", "error"], &(is_binary(Map.get(event, &1)) && Map.get(event, &1)))

    if is_binary(text) and String.starts_with?(String.trim_leading(text), "API Error:") and Regex.match?(@api_unreachable_pattern, text) and
         (Map.get(event, "is_error") == true or extract_turn_result(event).total_tokens == 0) do
      {:ok,
       %{
         provider: "anthropic",
         window: nil,
         scope: :all,
         resets_at: nil,
         utilization: nil,
         source: :api_unreachable,
         error: api_error_code(text)
       }}
    else
      :error
    end
  end

  # The agent could not sign in to the model API: Claude ends the turn at once with the provider's
  # refusal as its result (`Failed to authenticate. API Error: 403 …`, `Invalid API key`, an expired
  # OAuth token), and nothing was used. That is no answer of the agent's: it holds the provider as an
  # unreachable API does, with `cause: :sign_in` and the provider's message as the `error`.
  @sign_in_failed_pattern ~r/failed to authenticate|authentication_error|invalid api key|oauth token (?:has )?(?:expired|been revoked|revoked)|please run \/login|\bAPI Error: 40[13]\b/iu
  @sign_in_message_max 200

  defp sign_in_failed_from_result(event) do
    text = Enum.find_value(["result", "error"], &(is_binary(Map.get(event, &1)) && Map.get(event, &1)))

    if is_binary(text) and Regex.match?(@sign_in_failed_pattern, text) and
         (Map.get(event, "is_error") == true or extract_turn_result(event).total_tokens == 0) do
      {:ok,
       %{
         provider: "anthropic",
         window: nil,
         scope: :all,
         resets_at: nil,
         utilization: nil,
         source: :api_unreachable,
         cause: :sign_in,
         error: sign_in_message(text)
       }}
    else
      :error
    end
  end

  defp sign_in_message(text) do
    text
    |> String.split("\n", trim: true)
    |> hd()
    |> String.trim()
    |> String.slice(0, @sign_in_message_max)
  end

  defp api_error_code(text) do
    case Regex.run(@api_error_code_pattern, text, capture: :all_but_first) do
      [code] -> code
      nil -> "connection error"
    end
  end

  defp run_profile_provider(%{provider: provider}) when is_binary(provider), do: provider
  defp run_profile_provider(_profile), do: "anthropic"

  defp result_usage_limit(resets_at) do
    %{
      provider: "anthropic",
      window: nil,
      scope: :all,
      resets_at: resets_at,
      utilization: nil,
      overage: nil,
      source: :result_text
    }
  end

  defp relative_usage_limit([window_word, left], now) do
    window = window_from_word(window_word)
    %{result_usage_limit(relative_reset(left, now)) | window: window, scope: UsageLimit.scope_for_window(window)}
  end

  defp window_from_word(word) do
    case word |> String.trim() |> String.downcase() do
      "" -> nil
      "weekly" -> "seven_day"
      word when word in ["5-hour", "5 hour", "five-hour", "five hour"] -> "five_hour"
      word -> String.replace(word, ~r/[\s-]+/, "_")
    end
  end

  # `15h 11m`, `2d 3h`, `45m`, `1 day 2 hours`: the time left until the reset, from now. A text
  # with no amount in it leaves the reset unknown.
  @duration_part_pattern ~r/(\d+)\s*(d|h|m|s)[a-z]*/i
  @duration_unit_seconds %{"d" => 86_400, "h" => 3600, "m" => 60, "s" => 1}

  defp relative_reset(text, now) do
    case Regex.scan(@duration_part_pattern, text, capture: :all_but_first) do
      [] ->
        nil

      parts ->
        seconds = Enum.reduce(parts, 0, fn [amount, unit], acc -> acc + String.to_integer(amount) * Map.fetch!(@duration_unit_seconds, String.downcase(unit)) end)
        DateTime.add(now, seconds)
    end
  end

  defp epoch_capture_to_datetime([epoch]), do: epoch_to_datetime(String.to_integer(epoch))
  defp epoch_capture_to_datetime(_captures), do: nil

  # Symphony has no time zone database, so only UTC-like zones resolve to an
  # exact time; other zones leave the reset time unknown.
  defp reset_text_to_datetime([time_text, zone], now) do
    with {:ok, offset_seconds} <- utc_offset_seconds(String.trim(zone)),
         {:ok, date, time} <- parse_reset_wall_time(String.trim(time_text), DateTime.add(now, offset_seconds)) do
      next_reset(date, time, offset_seconds, now)
    else
      _unresolved -> nil
    end
  end

  defp reset_text_to_datetime(_captures, _now), do: nil

  defp utc_offset_seconds(zone) do
    case Regex.run(~r/^(?:UTC|GMT|Etc\/UTC|Etc\/GMT|Z)(?:\s*([+-])(\d{1,2})(?::?(\d{2}))?)?$/i, zone) do
      [_zone] -> {:ok, 0}
      [_zone, sign, hours] -> {:ok, signed_offset(sign, hours, "0")}
      [_zone, sign, hours, minutes] -> {:ok, signed_offset(sign, hours, minutes)}
      nil -> :error
    end
  end

  defp signed_offset(sign, hours, minutes) do
    seconds = String.to_integer(hours) * 3600 + String.to_integer(minutes) * 60
    if sign == "-", do: -seconds, else: seconds
  end

  @reset_time_pattern ~r/^(?:([A-Za-z]{3})[a-z]*\.?\s+(\d{1,2}),?\s+(?:at\s+)?)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)?$/i

  defp parse_reset_wall_time(text, local_now) do
    # `Regex.run/3` drops trailing groups that did not match.
    case Regex.run(@reset_time_pattern, text, capture: :all_but_first) do
      [_month, _day, _hour | _rest] = captures ->
        [month, day, hour, minute, meridiem] = captures ++ List.duplicate("", 5 - length(captures))

        with {:ok, time} <- reset_time(hour, minute, meridiem),
             {:ok, date} <- reset_date(month, day, DateTime.to_date(local_now)) do
          {:ok, date, time}
        end

      nil ->
        :error
    end
  end

  defp reset_time(hour, minute, meridiem) do
    hour = String.to_integer(hour)
    minute = if minute == "", do: 0, else: String.to_integer(minute)

    hour =
      case String.downcase(meridiem) do
        "am" when hour == 12 -> 0
        "pm" when hour < 12 -> hour + 12
        _ -> hour
      end

    Time.new(hour, minute, 0)
  end

  @months ~w(jan feb mar apr may jun jul aug sep oct nov dec)

  defp reset_date("", _day, today), do: {:ok, {:next, today}}

  defp reset_date(month, day, today) do
    case Enum.find_index(@months, &(&1 == String.downcase(month))) do
      nil -> :error
      index -> with {:ok, date} <- Date.new(today.year, index + 1, String.to_integer(day)), do: {:ok, {:on, date}}
    end
  end

  # A bare time is its next occurrence; a dated time that is already past is next year's.
  defp next_reset({:next, today}, time, offset_seconds, now) do
    candidate = wall_time_to_utc(today, time, offset_seconds)

    if DateTime.compare(candidate, now) == :gt,
      do: candidate,
      else: wall_time_to_utc(Date.add(today, 1), time, offset_seconds)
  end

  defp next_reset({:on, date}, time, offset_seconds, now) do
    candidate = wall_time_to_utc(date, time, offset_seconds)

    if DateTime.compare(candidate, now) == :gt,
      do: candidate,
      else: wall_time_to_utc(%{date | year: date.year + 1}, time, offset_seconds)
  end

  defp wall_time_to_utc(date, time, offset_seconds) do
    date
    |> DateTime.new!(time)
    |> DateTime.add(-offset_seconds)
  end

  defp issue_log_context(issue) when is_map(issue),
    do: "issue_id=#{inspect(Map.get(issue, :id))} issue_identifier=#{inspect(Map.get(issue, :identifier))}"

  defp issue_log_context(_issue), do: "issue_id=nil issue_identifier=nil"

  defp extract_turn_result(event) do
    usage = Map.get(event, "usage", %{})
    uncached_input_tokens = token_count(usage, "input_tokens", 0)
    output_tokens = token_count(usage, "output_tokens", 0)
    cached_input_tokens = token_count(usage, "cache_read_input_tokens", 0)
    cache_creation_input_tokens = token_count(usage, "cache_creation_input_tokens", 0)

    %{
      input_tokens: uncached_input_tokens + cached_input_tokens + cache_creation_input_tokens,
      uncached_input_tokens: uncached_input_tokens,
      cached_input_tokens: cached_input_tokens,
      cache_creation_input_tokens: cache_creation_input_tokens,
      output_tokens: output_tokens,
      total_tokens:
        token_count(usage, "total_tokens", nil) ||
          uncached_input_tokens + cached_input_tokens + cache_creation_input_tokens + output_tokens
    }
  end

  defp token_count(usage, key, default) when is_map(usage) and is_binary(key) do
    case Map.get(usage, key, default) do
      value when is_integer(value) and value >= 0 -> value
      _ -> default
    end
  end

  defp token_count(_usage, _key, default), do: default
end
