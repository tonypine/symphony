defmodule SymphonyElixir.UiDriver.PlaceCheck do
  @moduledoc """
  Opens every named place of an app with its params' examples and proves each, with no agent, so a place
  the manifest names is one QA can be put on.

  A place passes when, opened from another one, its proof shows, and shows nowhere else: on every place
  opened, each other place's proof is read too, and one that also holds there tells nothing apart (a
  header every page has). Only a place the open one is `over` may still hold under it.
  """

  alias SymphonyElixir.RepoManifest.Places
  alias SymphonyElixir.UiDriver.PlaceOpening

  @typedoc """
  How a place did: its name, why it failed (nil: it opened, and its proof is its own) and how long it took
  to open, its proof included (nil: it was never asked for).
  """
  @type outcome :: %{place: String.t(), problem: String.t() | nil, opened_ms: non_neg_integer() | nil}

  @typedoc """
  How the check acts on the app, each threading the caller's state: `open` puts it on a destination, and
  `holding` answers every place whose proof holds now (`SymphonyElixir.UiDriver.PlaceOpening.holding/2`).
  """
  @type app :: %{
          open: (Places.destination(), term() -> {PlaceOpening.answer(), term()}),
          holding: (Places.destination(), term() -> {PlaceOpening.answer(), term()})
        }

  @doc """
  Checks the places named in `names` (of all of the app's `places`), in that order. The first is opened
  from another place, so an app that starts on it proves nothing by staying there.
  """
  @spec run([String.t()], %{optional(String.t()) => Places.place()}, app(), term()) :: {[outcome()], term()}
  def run([], _places, _app, state), do: {[], state}

  def run([first | _others] = names, places, app, state) do
    state = leave(first, places, app, state)

    {opened_ms, {problems, state}} =
      Enum.map_reduce(names, {%{}, state}, fn name, {problems, state} ->
        destination = Places.example(places[name])
        asked_at = System.monotonic_time(:millisecond)
        {answer, state} = app.open.(destination, state)
        opened_ms = System.monotonic_time(:millisecond) - asked_at

        case answer do
          {:ok, _shown} -> {opened_ms, read_others(destination, names, places, app, problems, state)}
          failed -> {opened_ms, {add(problems, name, describe(failed)), state}}
        end
      end)

    {for({name, opened_ms} <- Enum.zip(names, opened_ms), do: %{place: name, problem: problems[name], opened_ms: opened_ms}), state}
  end

  # Somewhere else than `first`, that starts the app in no other settings; with no such place the app
  # is opened from wherever it starts.
  defp leave(first, places, app, state) do
    needed = [%{}, places[first].launch_settings]
    elsewhere? = fn {name, place} -> name != first and first not in PlaceOpening.under(name, places) and place.params == %{} and place.launch_settings in needed end

    case Enum.find(Enum.sort(places), elsewhere?) do
      {_name, elsewhere} -> elsewhere |> Places.example() |> app.open.(state) |> elem(1)
      nil -> state
    end
  end

  # A proof that holds here and is another place's is that place's problem, or this one's when the other
  # is not checked.
  defp read_others(%{name: name} = destination, names, places, app, problems, state) do
    case app.holding.(destination, state) do
      {{:ok, held}, state} ->
        allowed = [name | PlaceOpening.under(name, places)]
        not_its_own = for {other, _values} <- held, other not in allowed, do: other
        {Enum.reduce(not_its_own, problems, &add_shared(&2, &1, name, names)), state}

      {failed, state} ->
        {add(problems, name, "the app was on it, and the other places' proofs could not be read: #{describe(failed)}"), state}
    end
  end

  defp add_shared(problems, other, name, names) do
    if other in names,
      do: add(problems, other, "its proof also holds on `#{name}`, so it does not tell the place apart"),
      else: add(problems, name, "the proof of `#{other}` also holds on it, so that one does not tell the two apart")
  end

  # A place keeps the first thing found wrong with it.
  defp add(problems, name, problem), do: Map.put_new(problems, name, problem)

  defp describe({:error, code, detail}), do: "#{code}: #{detail}"
  defp describe({_gap_or_fault, body}), do: Jason.encode!(body)
end
