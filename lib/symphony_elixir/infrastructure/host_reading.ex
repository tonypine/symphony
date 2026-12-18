defmodule SymphonyElixir.Infrastructure.HostReading do
  @moduledoc """
  What Symphony reads of projects a person started on a host, to take them over
  (`SymphonyElixir.Infrastructure.Adoption`): their facts (`projects/2`), which hold no secret, and the passwords
  of one's services (`passwords/3`), read from the files they mount. The question goes over the host's command
  stream and its agent posts the answer (`answer/3`, `POST /agent/readings/:id`), which only the host that was
  asked can give, once. A password goes from the agent to who asked, and is in no log, event or record here.
  """

  use GenServer

  alias SymphonyElixir.Infrastructure.{CommandStream, Entity}

  # The agent gives up on a reading after 30 seconds and says so.
  @within_ms 45_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, :ok, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The facts of the Compose projects `names` on `host_id`: containers, networks, volumes and files, each file by name and size only."
  @spec projects(String.t(), [String.t()]) :: {:ok, [map()]} | {:error, String.t()}
  def projects(host_id, names) when is_binary(host_id) and is_list(names) do
    case ask(host_id, %{type: "host.read_projects", projects: names}) do
      {:ok, %{"projects" => projects}} when is_list(projects) -> {:ok, projects}
      {:away, sentence} -> {:error, sentence}
      refused -> unread(refused)
    end
  end

  @doc "How many bytes each data service of the Compose project `project` on `host_id` holds, by service; one that can't be read is left out."
  @spec data_sizes(String.t(), String.t()) :: {:ok, %{String.t() => non_neg_integer()}} | {:error, String.t()}
  def data_sizes(host_id, project) when is_binary(host_id) and is_binary(project) do
    case ask(host_id, %{type: "host.read_projects", projects: [project], sizes: true}) do
      {:ok, %{"projects" => [%{"containers" => containers}]}} when is_list(containers) ->
        {:ok, for(%{"service" => service, "data_bytes" => bytes} when is_integer(bytes) <- containers, into: %{}, do: {service, bytes})}

      {:away, sentence} ->
        {:error, sentence}

      refused ->
        unread(refused)
    end
  end

  @doc "The passwords of `project`'s services on `host_id`, by service: `secrets` names the file each one mounts. `:away` is a host that is not connected, or that left without answering."
  @spec passwords(String.t(), String.t(), %{String.t() => String.t()}) ::
          {:ok, %{String.t() => String.t()}} | {:away, String.t()} | {:error, String.t()}
  def passwords(host_id, project, secrets) when is_binary(host_id) and is_binary(project) and is_map(secrets) do
    case ask(host_id, %{type: "host.read_passwords", project: project, secrets: secrets}) do
      {:ok, %{"passwords" => passwords}} when is_map(passwords) -> {:ok, passwords}
      refused -> unread(refused)
    end
  end

  defp unread({:away, sentence}), do: {:away, sentence}
  defp unread({:ok, %{"error" => error}}) when is_binary(error), do: {:error, "The host could not read it: #{error}."}
  defp unread({:ok, _other}), do: {:error, "The host's answer could not be read."}

  defp ask(host_id, command), do: GenServer.call(__MODULE__, {:ask, host_id, command}, @within_ms + 5_000)

  @doc "Takes `host_id`'s answer to the reading `id`: `:not_found` when none of that id waits for it."
  @spec answer(String.t(), String.t(), map()) :: :ok | {:error, :not_found}
  def answer(host_id, id, answer) when is_binary(host_id) and is_binary(id) and is_map(answer), do: GenServer.call(__MODULE__, {:answer, host_id, id, answer})

  @impl true
  def init(:ok), do: {:ok, %{}}

  @impl true
  def handle_call({:ask, host_id, command}, from, waiting) do
    if CommandStream.connected?(host_id) do
      id = Entity.new_id("hrd", DateTime.utc_now())
      {:ok, _command_id} = CommandStream.send(host_id, Map.merge(command, %{host_id: host_id, request_id: id}))
      timer = Process.send_after(self(), {:unanswered, id}, @within_ms)
      {:noreply, Map.put(waiting, id, %{host_id: host_id, from: from, timer: timer, type: command.type})}
    else
      {:reply, {:away, "The host is not connected."}, waiting}
    end
  end

  def handle_call({:answer, host_id, id, answer}, _from, waiting) do
    case waiting do
      %{^id => %{host_id: ^host_id} = asked} ->
        Process.cancel_timer(asked.timer)
        GenServer.reply(asked.from, {:ok, answer})
        {:reply, :ok, Map.delete(waiting, id)}

      _none ->
        {:reply, {:error, :not_found}, waiting}
    end
  end

  @impl true
  def handle_info({:unanswered, id}, waiting) do
    {asked, waiting} = Map.pop(waiting, id)

    if asked do
      :ok = CommandStream.withdraw(asked.host_id, asked.type)
      GenServer.reply(asked.from, {:away, "The host did not answer."})
    end

    {:noreply, waiting}
  end

  # A password a person is given back must not be in a crash's report.
  @impl true
  def format_status(status), do: Map.new(status, fn {key, value} -> {key, if(key in [:message, :state], do: :hidden, else: value)} end)
end
