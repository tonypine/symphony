defmodule SymphonyElixir.Infrastructure.ClaudeLogin do
  @moduledoc """
  Connects Claude: Symphony runs Claude Code's own login, `claude setup-token`, in a pseudo-terminal
  it owns, and keeps the long-lived token it prints as Symphony's own secret
  (`SymphonyElixir.Infrastructure.put_claude_token/1`), the token every run on a host gets.

  The login runs where the browser may not be: Symphony's machine may be a server. So the CLI is
  kept from opening a browser (`BROWSER` names a program that does nothing), and the person opens
  the address it prints (`start/1` answers it), signs in, and pastes the code the sign-in page shows
  (`submit_code/3`), which Symphony types into the CLI. The pseudo-terminal is `script(1)`, as on
  macOS and on Linux; it is 400 columns wide, so no line of the CLI's wraps. The CLI is `claude` on
  Symphony's `PATH` (the Claude Code runs on hosts use is pinned and fetched by the hosts, not by
  Symphony), or the `:claude_login` app env's `command`.

  One login at a time: a second start ends the first. A login ends when the token is stored, when
  the CLI says the sign-in failed (a wrong code: the reason is the CLI's), when the CLI exits, when
  no code comes within 10 minutes of the address, and when the CLI does not finish within 2 minutes
  of the code; its CLI is then killed. A late `submit_code/3` for a login that ended answers why it
  ended. Nothing is stored unless the CLI printed a token.

  The token passes from the CLI's output (`SymphonyElixir.Infrastructure.ClaudeLogin.Output`, the
  only module that reads it) to the store, and nowhere else: it is in no answer, log, event or
  error, and the process's state is redacted from crash reports and `:sys.get_status/1`.
  """

  use GenServer

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.ClaudeLogin.Output

  @start_wait_ms 30_000
  @code_wait_ms 600_000
  @finish_wait_ms 120_000
  # The code and the Enter that sends it go apart: Ink reads keys typed together as one paste.
  @enter_delay_ms 300
  @printed_kept_bytes 65_536
  @columns 400
  @rows 50

  @type reason ::
          :claude_code_not_found
          | :no_pseudo_terminal
          | :no_authorization_url
          | :no_code
          | :finish_timeout
          | :replaced
          | :code_already_sent
          | {:missing_field, String.t()}
          | {:unknown_login, String.t()}
          | {:claude_code_exited, integer()}
          | {:claude_login_failed, String.t()}

  @doc """
  Starts the login server. `options`: `name`; `store`, the function given the token, answering
  what `submit_code/3` answers (default `SymphonyElixir.Infrastructure.put_claude_token/1`); and the
  waits `start_wait_ms`, `code_wait_ms`, `finish_wait_ms`, for tests.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options \\ []), do: GenServer.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))

  @doc """
  Starts a login (ending one under way) and answers its id and the address the person opens to sign
  in, once the CLI asks for the code. `opts`: `server`.
  """
  @spec start(keyword()) :: {:ok, %{login_id: String.t(), url: String.t()}} | {:error, reason()}
  def start(opts \\ []), do: GenServer.call(server(opts), :start, :infinity)

  @doc """
  Types `code`, the one the sign-in page showed, into login `login_id`'s CLI and answers what the
  store answered for the token the CLI printed, or why the login ended. `opts`: `server`.
  """
  @spec submit_code(String.t(), String.t(), keyword()) :: term() | {:error, reason()}
  def submit_code(login_id, code, opts \\ []) when is_binary(login_id) and is_binary(code) do
    case clean_code(code) do
      {:ok, code} -> GenServer.call(server(opts), {:submit_code, login_id, code}, :infinity)
      error -> error
    end
  end

  @doc """
  The sentence a person reads for why a login could not start or ended. A reason that is not a
  login's gets one plain sentence, never the reason itself.
  """
  @spec reason_message(term()) :: String.t()
  def reason_message({:claude_login_failed, why}), do: why
  def reason_message(:claude_code_not_found), do: "Claude Code (claude) is not installed on Symphony's machine."
  def reason_message(:no_pseudo_terminal), do: "Symphony's machine has no script command to run Claude Code's login in."
  def reason_message(:no_authorization_url), do: "Claude Code did not show a sign-in address within 30 seconds."
  def reason_message(:no_code), do: "No code came within 10 minutes, so the sign-in ended. Connect again."
  def reason_message(:finish_timeout), do: "Claude Code did not finish the sign-in within 2 minutes of the code."
  def reason_message(:replaced), do: "Another sign-in started, so this one ended."
  def reason_message(:code_already_sent), do: "The code was already sent; the sign-in is finishing."
  def reason_message({:missing_field, "code"}), do: "Paste the code the sign-in page shows."
  def reason_message({:unknown_login, _login_id}), do: "This sign-in has ended. Connect again."
  def reason_message({:claude_code_exited, status}), do: "Claude Code ended the sign-in before it finished (exit status #{status})."
  def reason_message(_reason), do: "Claude Code's sign-in failed. Connect again."

  @doc """
  The program and arguments that run `executable setup-token` in a pseudo-terminal of `script(1)`
  on `os_type` (`:os.type/0`), 400 columns wide; nil without `script`.
  """
  @spec command(String.t(), {atom(), atom()}, String.t() | nil) :: {String.t(), [String.t()]} | nil
  def command(executable, os_type, script \\ System.find_executable("script")) do
    inner = "stty cols #{@columns} rows #{@rows} 2>/dev/null; exec #{shell_quote(executable)} setup-token"

    case {script, os_type} do
      {nil, _os_type} -> nil
      {script, {:unix, :darwin}} -> {script, ["-q", "/dev/null", "/bin/sh", "-c", inner]}
      {script, _linux} -> {script, ["-q", "-e", "-c", inner, "/dev/null"]}
    end
  end

  # Server

  @impl true
  def init(options) do
    Process.flag(:trap_exit, true)

    waits = %{
      start: Keyword.get(options, :start_wait_ms, @start_wait_ms),
      code: Keyword.get(options, :code_wait_ms, @code_wait_ms),
      finish: Keyword.get(options, :finish_wait_ms, @finish_wait_ms)
    }

    {:ok, %{login: nil, ended: nil, store: Keyword.get(options, :store, &Infrastructure.put_claude_token/1), waits: waits}}
  end

  @impl true
  def handle_call(:start, from, state) do
    state = end_login(state, :replaced)

    case open() do
      {:ok, port} ->
        login = %{id: new_id(), port: port, os_pid: os_pid(port), printed: "", phase: :starting}
        login = Map.merge(login, %{caller: from, timer: nil})
        {:noreply, %{state | login: arm(login, :no_authorization_url, state.waits.start)}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:submit_code, id, code}, from, %{login: %{id: id, phase: :awaiting_code} = login} = state) do
    true = Port.command(login.port, code)
    Process.send_after(self(), {:press_enter, id}, @enter_delay_ms)
    login = arm(%{login | phase: :finishing, caller: from}, :finish_timeout, state.waits.finish)
    {:noreply, %{state | login: login}}
  end

  def handle_call({:submit_code, id, _code}, _from, %{login: %{id: id}} = state), do: {:reply, {:error, :code_already_sent}, state}
  def handle_call({:submit_code, id, _code}, _from, %{ended: {id, reason}} = state), do: {:reply, {:error, reason}, state}
  def handle_call({:submit_code, id, _code}, _from, state), do: {:reply, {:error, {:unknown_login, id}}, state}

  @impl true
  def handle_info({port, {:data, data}}, %{login: %{port: port} = login} = state) do
    printed = binary_part_tail(login.printed <> data, @printed_kept_bytes)
    {:noreply, read(%{login | printed: printed}, state)}
  end

  def handle_info({port, {:exit_status, status}}, %{login: %{port: port} = login} = state) do
    # A token printed just before the CLI exited is still kept, even with nothing printed after it.
    state = read(%{login | printed: login.printed <> "\n"}, state)

    case state.login do
      %{port: ^port} -> {:noreply, finish(state, {:error, {:claude_code_exited, status}})}
      _ended -> {:noreply, state}
    end
  end

  def handle_info({:press_enter, id}, %{login: %{id: id, port: port}} = state) do
    true = Port.command(port, "\r")
    {:noreply, state}
  end

  def handle_info({:timeout, timer, reason}, %{login: %{timer: timer}} = state), do: {:noreply, finish(state, {:error, reason})}

  # A port's message after its login ended, a late Enter or timer, an exit of the closed port.
  def handle_info(_stale, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _state = end_login(state, :replaced)
    :ok
  end

  # The CLI's output can hold the token: it is never in a crash report or a status read.
  @impl true
  def format_status(status) do
    status
    |> Map.replace_lazy(:state, &redacted/1)
    |> Map.replace_lazy(:message, &redacted_message/1)
  end

  defp redacted(%{login: %{} = login} = state), do: %{state | login: %{login | printed: :redacted}}
  defp redacted(state), do: state

  defp redacted_message({:submit_code, id, _code}), do: {:submit_code, id, :redacted}
  defp redacted_message({port, {:data, _data}}) when is_port(port), do: {port, {:data, :redacted}}
  defp redacted_message(message), do: message

  # What the CLI printed so far, read for the login's phase.
  defp read(%{phase: :starting, printed: printed} = login, state) do
    with url when is_binary(url) <- Output.authorization_url(printed),
         true <- Output.asks_for_code?(printed) do
      GenServer.reply(login.caller, {:ok, %{login_id: login.id, url: url}})
      %{state | login: arm(%{login | phase: :awaiting_code, caller: nil}, :no_code, state.waits.code)}
    else
      _not_yet -> %{state | login: login}
    end
  end

  defp read(%{phase: :finishing, printed: printed} = login, state) do
    state = %{state | login: login}

    case Output.token(printed) do
      token when is_binary(token) ->
        finish(state, state.store.(token))

      nil ->
        case Output.failure(printed) do
          why when is_binary(why) -> finish(state, {:error, {:claude_login_failed, why}})
          nil -> state
        end
    end
  end

  defp read(login, state), do: %{state | login: login}

  # Ends the login with `answer`, given to whoever waits on it, and remembers why it ended.
  defp finish(%{login: login} = state, answer) do
    if login.caller, do: GenServer.reply(login.caller, answer)
    kill(login)
    %{state | login: nil, ended: ended(login.id, answer)}
  end

  defp ended(id, {:error, reason}), do: {id, reason}
  defp ended(_id, _stored), do: nil

  defp end_login(%{login: nil} = state, _reason), do: state
  defp end_login(state, reason), do: finish(state, {:error, reason})

  defp arm(login, reason, wait_ms) do
    if login.timer, do: :erlang.cancel_timer(login.timer)
    %{login | timer: :erlang.start_timer(wait_ms, self(), reason)}
  end

  defp open do
    executable = Keyword.get(Application.get_env(:symphony_elixir, :claude_login, []), :command) || System.find_executable("claude")

    with {:executable, executable} when is_binary(executable) <- {:executable, executable},
         {:command, {program, args}} <- {:command, command(executable, :os.type())} do
      {:ok, Port.open({:spawn_executable, program}, [:binary, :exit_status, :stderr_to_stdout, args: args, cd: System.tmp_dir!(), env: env()])}
    else
      {:executable, nil} -> {:error, :claude_code_not_found}
      {:command, nil} -> {:error, :no_pseudo_terminal}
    end
  end

  # No browser opens: the person opens the address wherever they are. No token Symphony's own
  # environment may hold reaches the login.
  defp env do
    browser = System.find_executable("true") || "/usr/bin/true"
    [{~c"BROWSER", String.to_charlist(browser)}, {~c"TERM", ~c"xterm-256color"}, {~c"CLAUDE_CODE_OAUTH_TOKEN", false}]
  end

  # Nil once the CLI is gone, which may be at once.
  defp os_pid(port), do: with({:os_pid, os_pid} <- Port.info(port, :os_pid), do: Integer.to_string(os_pid))

  # The CLI first (the child of `script`), then `script`; the port closes as `script` exits, and its
  # exit is then a stale message. A CLI left without `script` gets the terminal's hang-up.
  defp kill(%{os_pid: os_pid}) do
    for os_pid <- List.wrap(os_pid) do
      if pkill = System.find_executable("pkill"), do: System.cmd(pkill, ["-KILL", "-P", os_pid], stderr_to_stdout: true)
      _script = System.cmd("kill", ["-KILL", os_pid], stderr_to_stdout: true)
    end

    :ok
  end

  defp clean_code(code) do
    code = String.trim(code)
    if code != "" and String.printable?(code) and not String.match?(code, ~r/[\x00-\x20\x7f]/), do: {:ok, code}, else: {:error, {:missing_field, "code"}}
  end

  defp binary_part_tail(binary, keep) when byte_size(binary) <= keep, do: binary
  defp binary_part_tail(binary, keep), do: binary_part(binary, byte_size(binary) - keep, keep)

  defp shell_quote(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"
  defp new_id, do: "cll_" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
  defp server(opts), do: Keyword.get(opts, :server, __MODULE__)
end
