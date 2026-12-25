defmodule SymphonyElixir.Infrastructure.PublishedImages do
  @moduledoc """
  Which commits have their images in the registry, for the list of versions, without asking the registry for every commit
  at every look (`SymphonyElixir.Infrastructure.PublishedImage`).

  What was found is kept for good. What was not is asked for again when a workflow run or a check suite on that commit ends
  (`ci_finished/1`), and when someone looks: after a minute for a commit of the last day, after a day for an older one.
  The asking goes on in the background, one at a time, so a look never waits for the registry; when an answer changed
  something, an event has the page read again. What kept the registry from answering is told, and is never "no image".

  Nothing is deployed from what is kept here: a deploy asks the registry itself.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{Entity, PublishedImage, Registry, Store}
  alias SymphonyElixir.TicketEvents

  @recent_seconds 60
  @old_seconds 24 * 60 * 60
  # How long a registry that did not answer is left alone.
  @refused_seconds 60

  @typedoc "The images one commit needs, each a name without a tag, and when Symphony learned that its last workflow run ended (`built_at`), nil for none."
  @type wanted :: %{
          required(:commit) => String.t(),
          required(:committed_at) => String.t(),
          required(:images) => [String.t()],
          optional(:built_at) => String.t() | nil
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Whether each commit of `wanted` has all its images, by commit: `published`, `none`, or `unknown` for one never answered
  for; since when a missing one is known to be (`checked_at`); and why the registry gave no answer when it was asked last, nil
  when it did. What is due is asked for meanwhile.
  """
  @spec read([wanted()], DateTime.t(), GenServer.server()) :: %{by_commit: %{String.t() => String.t()}, checked_at: %{String.t() => String.t()}, problem: String.t() | nil}
  def read(wanted, now \\ DateTime.utc_now(), server \\ __MODULE__) do
    kept = Store.read(fn -> Map.new(Store.all(PublishedImage), &{{&1.image, &1.commit}, &1}) end)

    due =
      for %{commit: commit, images: images} = version <- wanted,
          image <- images,
          due?(kept[{image, commit}], version, now),
          do: {image, commit}

    problem = GenServer.call(server, {:ask, due})
    by_commit = Map.new(wanted, fn %{commit: commit, images: images} -> {commit, state(Enum.map(images, &kept[{&1, commit}]))} end)

    checked_at =
      for %{commit: commit, images: images} <- wanted,
          at = missing_since(images, commit, kept),
          into: %{},
          do: {commit, at}

    %{by_commit: by_commit, checked_at: checked_at, problem: if(Enum.any?(by_commit, &match?({_commit, "unknown"}, &1)) or due != [], do: problem)}
  end

  defp missing_since(images, commit, kept) do
    Enum.min(for(image <- images, %{published: false, checked_at: at} <- [kept[{image, commit}]], do: at), fn -> nil end)
  end

  defp state(rows) do
    cond do
      Enum.any?(rows, &match?(%{published: false}, &1)) -> "none"
      # A commit from before the repository could be deployed needs none, and has none.
      rows == [] -> "none"
      Enum.any?(rows, &is_nil/1) -> "unknown"
      true -> "published"
    end
  end

  defp due?(nil, _version, _now), do: true
  defp due?(%{published: true}, _version, _now), do: false

  defp due?(%{checked_at: checked_at}, %{committed_at: committed_at} = version, now) do
    wait = if seconds_since(committed_at, now) < @old_seconds, do: @recent_seconds, else: @old_seconds
    # An answer from before its last workflow run ended is none.
    checked_at < (version[:built_at] || "") or seconds_since(checked_at, now) >= wait
  end

  defp seconds_since(at, now) do
    {:ok, at, _offset} = DateTime.from_iso8601(at)
    DateTime.diff(now, at)
  end

  @doc "A workflow run or a check suite on `commit` ended: what was not published for it is asked for again now."
  @spec ci_finished(String.t(), GenServer.server()) :: :ok
  def ci_finished(commit, server \\ __MODULE__) when is_binary(commit) do
    case Store.read(fn -> missing(commit) end) do
      [_one | _more] = missing -> GenServer.cast(server, {:ask_again, missing})
      _none_or_unread -> :ok
    end
  end

  defp missing(commit) do
    for %{published: false, image: image} <- Store.where(PublishedImage, :commit, commit), do: {image, commit}
  end

  # The one who asks

  @impl true
  def init(_opts), do: {:ok, %{waiting: [], asking: nil, problem: nil, left_until: nil, changed?: false}}

  @impl true
  def handle_call({:ask, due}, _from, state) do
    state = if left_alone?(state), do: state, else: ask(state, due)
    {:reply, state.problem, state}
  end

  @impl true
  def handle_cast({:ask_again, missing}, state) do
    # Told whatever the answer: a version whose build ended is being read until then.
    {:noreply, state |> Map.merge(%{left_until: nil, changed?: true}) |> ask(missing)}
  end

  @impl true
  def handle_info({reference, answer}, %{asking: %{ref: reference}} = state) do
    Process.demonitor(reference, [:flush])
    {:noreply, next(%{state | asking: nil}, answer)}
  end

  def handle_info({:DOWN, reference, :process, _pid, reason}, %{asking: %{ref: reference}} = state) do
    Logger.error("Published images could not be asked for reason=#{inspect(reason)}")
    {:noreply, next(%{state | asking: nil}, {:error, "#{Registry.host()} could not be asked for the images."})}
  end

  defp left_alone?(%{left_until: nil}), do: false
  defp left_alone?(%{left_until: until}), do: System.monotonic_time(:second) < until

  defp ask(state, more), do: carry_on(%{state | waiting: Enum.uniq(state.waiting ++ more)})

  defp carry_on(%{asking: nil, waiting: [next | waiting]} = state) do
    task = Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn -> look_up(next) end)
    %{state | asking: task, waiting: waiting}
  end

  defp carry_on(state), do: state

  # One refusal stands for all: the registry and the credential are the same for every image.
  defp next(state, {:error, sentence}) do
    if sentence != state.problem, do: tell(%{problem: sentence})
    %{state | waiting: [], problem: sentence, left_until: System.monotonic_time(:second) + @refused_seconds}
  end

  defp next(state, changed?) do
    state = %{state | problem: nil, left_until: nil}
    # Told once for all that was asked for together.
    changed? = changed? or state.changed?
    if state.waiting == [] and changed?, do: tell(%{})
    carry_on(%{state | changed?: changed? and state.waiting != []})
  end

  defp look_up({image, commit}) do
    with {:ok, credential} <- credential(),
         {:ok, published?} <- published?(image, commit, credential) do
      keep(image, commit, published?)
    else
      {:error, {:registry, sentence}} -> {:error, sentence}
      {:error, reason} -> {:error, Infrastructure.refusal_message(reason)}
    end
  end

  defp credential, do: if(Registry.stated?(), do: {:ok, %{}}, else: Infrastructure.stored_image_pull_credential())

  # Which platforms it is built for is the deploy's question: the list says only that there is one.
  defp published?(image, commit, credential) do
    case Registry.digest(image, commit, "linux-amd64", credential) do
      {:ok, _digest} -> {:ok, true}
      {:error, {:other_platforms, _platforms}} -> {:ok, true}
      {:error, reason} when reason in [:not_published, :other_registry] -> {:ok, false}
      {:error, {:refused, status}} -> {:error, {:registry, "#{Registry.host()} refused the image pull credential (#{status})."}}
      {:error, {:answered, status}} -> {:error, {:registry, "#{Registry.host()} answered with an error (#{status})."}}
      {:error, :unreachable} -> {:error, {:registry, "#{Registry.host()} could not be reached."}}
      {:error, :unreadable} -> {:error, {:registry, "#{Registry.host()}'s answer could not be read."}}
    end
  end

  @doc """
  Whether all the `images` of `commit` are in the registry, asked now for those not found yet unless the last answer is less
  than a minute old: the one who asks waits. Else why the registry gave no answer.
  """
  @spec published_now?(String.t(), [String.t()]) :: boolean() | {:error, String.t()}
  def published_now?(commit, images) do
    kept = Store.read(fn -> Map.new(Store.where(PublishedImage, :commit, commit), &{&1.image, &1}) end)
    now = DateTime.utc_now()

    Enum.reduce_while(images, true, fn image, true ->
      case fresh(kept[image], now) || look_up({image, commit}) do
        {:error, sentence} -> {:halt, {:error, sentence}}
        _answered -> found(published_in_store?(image, commit))
      end
    end)
  end

  defp found(true), do: {:cont, true}
  defp found(false), do: {:halt, false}

  defp fresh(%{published: true}, _now), do: :fresh
  defp fresh(%{checked_at: at}, now), do: if(seconds_since(at, now) < @recent_seconds, do: :fresh)
  defp fresh(nil, _now), do: nil

  defp published_in_store?(image, commit), do: Store.read(fn -> Enum.any?(Store.where(PublishedImage, :commit, commit), &(&1.image == image and &1.published)) end)

  # Answers whether that is news.
  defp keep(image, commit, published?) do
    now = DateTime.utc_now()
    changes = %{published: published?, checked_at: DateTime.to_iso8601(now)}

    {:ok, changed?, []} =
      Store.write(fn ->
        case Enum.find(Store.where(PublishedImage, :commit, commit), &(&1.image == image)) do
          nil ->
            :ok = Store.insert(PublishedImage, Entity.new(PublishedImage, Map.merge(changes, %{image: image, commit: commit}), now))
            {:ok, true, []}

          row ->
            {:ok, _row} = Store.update(PublishedImage, row.id, changes, now)
            {:ok, row.published != published?, []}
        end
      end)

    changed?
  end

  defp tell(payload) do
    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)
    {:ok, event} = TicketEvents.build(repo_key, issue_id, "infrastructure.published_images_read", Map.put(payload, :registry, "ghcr.io"), at: DateTime.utc_now())
    {:ok, :told, _events} = Store.write(fn -> {:ok, :told, [event]} end)
    :ok
  end
end
