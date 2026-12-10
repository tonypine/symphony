defmodule SymphonyElixir.Config.Parsed do
  @moduledoc """
  What a config parse gave, kept while its input stays the same.

  `SymphonyElixir.Config` reads the settings many times a second, and parsing them (an Ecto cast of
  the whole schema) is by far most of a read. A parse is a function of what it is given and of
  the process's surroundings (the environment variables a `$NAME` reference reads, the folder a
  relative path is expanded in, where `symphony.yml` is), so `fetch/3` keeps the last result of
  each `slot` with both, and hands it out again while neither changed. Nothing is ever served
  stale: an edited file is another input (`SymphonyElixir.Config.Cache` hands out another map),
  and so the next read parses.

  `fetch/3` also gives a token of the kept parse, new each time the slot parses: a parse made from
  another parse's result names that token as its input instead of comparing the whole result.

  `pinned/1` runs one piece of work (building one payload, publishing one snapshot) on one read of
  the config: each `pin/2` inside it runs once and is answered from the first read after that, in
  that process and until the work returns. Work that reads the settings once per ticket reads the
  files once.
  """

  @pin {__MODULE__, :pin}

  @type slot :: term()

  @doc """
  The result of `parse` for `input`, with the token of that parse: the one kept for `slot` when its
  input and the surroundings are the same, else a new one.
  """
  @spec fetch(slot(), term(), (-> result)) :: {reference(), result} when result: term()
  def fetch(slot, input, parse) when is_function(parse, 0) do
    surroundings = surroundings()

    case :persistent_term.get({__MODULE__, slot}, nil) do
      {^input, ^surroundings, stamp, result} ->
        {stamp, result}

      _other ->
        kept = {make_ref(), parse.()}
        :persistent_term.put({__MODULE__, slot}, {input, surroundings, elem(kept, 0), elem(kept, 1)})
        kept
    end
  end

  @doc "Runs `work` on one read of the config (see the moduledoc). A `pinned/1` inside another shares the outer one's read."
  @spec pinned((-> result)) :: result when result: term()
  def pinned(work) when is_function(work, 0) do
    case Process.get(@pin) do
      nil ->
        Process.put(@pin, %{})

        try do
          work.()
        after
          Process.delete(@pin)
        end

      _pinned ->
        work.()
    end
  end

  @doc "The result of `read`: inside `pinned/1`, the one the first `pin/2` of `key` read."
  @spec pin(term(), (-> result)) :: result when result: term()
  def pin(key, read) when is_function(read, 0) do
    case Process.get(@pin) do
      nil ->
        read.()

      %{^key => result} ->
        result

      _pinned ->
        result = read.()
        Process.put(@pin, Map.put(Process.get(@pin), key, result))
        result
    end
  end

  # What a parse reads besides its input. `File.cwd/0` is where a relative path expands.
  defp surroundings do
    {System.get_env(), Application.get_env(:symphony_elixir, :symphony_file_path), File.cwd()}
  end
end
