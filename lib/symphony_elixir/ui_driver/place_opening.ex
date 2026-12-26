defmodule SymphonyElixir.UiDriver.PlaceOpening do
  @moduledoc """
  Puts an app on one of its named places (`SymphonyElixir.RepoManifest.Places`), and says which of them
  shows, over the core methods every UI adapter has (`open`, `find`, `click`, `type`, `key`, `status`),
  so each platform opens, proves, answers and fails alike. An adapter never learns of a place.

  `open/3` takes the place's one way (a location, a request the app reads, or its recorded steps), then
  reads the proof until it is on screen: what opened it never counts as proof, the app's own answer
  included. Its errors are an adapter's code when the way itself failed, and `place_not_shown` when the
  way worked and the proof did not show; both say what was expected and what shows instead.

  `showing/2` reads every place's proof. A param in a proof's `report` field is read back from the
  report, so a record's page is told with its id; one that only an element names is known for the
  place opened last (`known`).

  `request` sends one call to the app's adapter and threads the caller's own state, so the QA tools'
  gaps and faults pass through as they are.
  """

  alias SymphonyElixir.RepoManifest.Places
  alias SymphonyElixir.UiDriver.KeyPress

  @locator_fields ~w(role name test_id text)
  @shown_within_ms 15_000
  @poll_ms 250
  @path "path"
  @param ~r/\{([a-z][a-z0-9_]*)\}/

  @typedoc "An adapter's answer, or what the caller makes of one it answers itself (a gap, a fault)."
  @type answer :: {:ok, map()} | {:error, String.t(), String.t()} | {atom(), map()}
  @type request :: (String.t(), map(), state :: term() -> {answer(), term()})

  @typedoc """
  What the opening needs: the app's `places` by name, how a call is sent (`request`), the caller's
  `state`, the destination opened last (`known`), how long a proof has to show and how often it is read.
  """
  @type session :: %{
          required(:places) => %{optional(String.t()) => Places.place()},
          required(:request) => request(),
          optional(:known) => Places.destination() | nil,
          optional(:shown_within_ms) => pos_integer(),
          optional(:poll_ms) => non_neg_integer()
        }

  @typedoc "A place that shows, as the tools answer it: its name and its params' values."
  @type shown :: %{String.t() => String.t() | map()}

  @doc "Opens `destination` and waits for its proof. Answers the place and its params, once it shows."
  @spec open(Places.destination(), session(), term()) :: {answer(), term()}
  def open(destination, session, state) do
    with {{:ok, _opened}, state} <- take_way(destination, session, state),
         {true, state} <- await_proof(destination.proof, session, state, deadline(session)) do
      {{:ok, shown(destination.name, destination.values)}, state}
    else
      {false, state} -> not_shown(destination, session, state)
      {{:error, code, detail}, state} -> failed_way(destination, code, detail, session, state)
      {gap_or_fault, state} -> {gap_or_fault, state}
    end
  end

  defp take_way(%{open: %{"steps" => steps}}, session, state), do: take_steps(steps, session, state)
  defp take_way(%{open: %{"request" => request}}, session, state), do: session.request.("open", %{"request" => request}, state)
  defp take_way(%{open: open}, session, state), do: session.request.("open", %{"location" => open["url"] || open["deep_link"]}, state)

  defp take_steps(steps, session, state) do
    steps
    |> Enum.with_index(1)
    |> Enum.reduce_while({{:ok, %{}}, state}, fn {step, number}, {_taken, state} ->
      case take_step(step, session, state) do
        {{:ok, _result}, state} -> {:cont, {{:ok, %{}}, state}}
        {{:error, code, detail}, state} -> {:halt, {{:error, code, "step #{number}, #{Jason.encode!(step)}: #{detail}"}, state}}
        stopped -> {:halt, stopped}
      end
    end)
  end

  defp take_step(%{"open" => name}, session, state), do: session.places |> Map.fetch!(name) |> Places.example() |> open(session, state)

  defp take_step(%{"key" => written}, session, state) do
    case KeyPress.read(written) do
      {:ok, press} -> session.request.("key", press, state)
      {:error, detail} -> {{:error, "invalid_params", detail}, state}
    end
  end

  defp take_step(%{"click" => locator}, session, state), do: act_on(locator, session, state, &{"click", %{"target" => &1}})
  defp take_step(%{"wait_for" => locator}, session, state), do: await_visible(locator, session, state, deadline(session))

  defp take_step(%{"type" => %{"target" => locator, "text" => text}}, session, state),
    do: act_on(locator, session, state, &{"type", %{"target" => &1, "text" => text, "replace" => true}})

  # An element found may leave the view before the act reaches it (a list that loads): it is looked up again, once.
  defp act_on(locator, session, state, call, tries \\ 2) do
    with {{:ok, %{"handle" => handle}}, state} <- await_visible(locator, session, state, deadline(session)) do
      {method, params} = call.(%{"handle" => handle})

      case session.request.(method, params, state) do
        {{:error, "stale", _detail}, state} when tries > 1 -> act_on(locator, session, state, call, tries - 1)
        acted -> acted
      end
    end
  end

  defp await_visible(locator, session, state, deadline) do
    case until(deadline, session, state, &find_visible(locator, session, &1), &match?({{:ok, nil}, _state}, &1)) do
      {{:ok, nil}, state} -> {{:error, "not_found", "nothing matching #{Jason.encode!(locator)} shows"}, state}
      found_or_failed -> found_or_failed
    end
  end

  # Reads until what it reads is no longer `not_yet?`, or the deadline passed: the last one read.
  defp until(deadline, session, state, read, not_yet?) do
    {_answer, state} = last = read.(state)

    if not_yet?.(last) and System.monotonic_time(:millisecond) < deadline do
      Process.sleep(Map.get(session, :poll_ms, @poll_ms))
      until(deadline, session, state, read, not_yet?)
    else
      last
    end
  end

  # A place's texts are whole: "Not saved" never proves the place that shows "Saved".
  defp find_visible(locator, session, state) do
    params = if is_map_key(locator, "text"), do: Map.put(locator, "whole_text_only", true), else: locator

    case session.request.("find", params, state) do
      {{:ok, %{"elements" => elements}}, state} -> {{:ok, Enum.find(elements, &("visible" in &1["states"]))}, state}
      {{:error, code, _detail}, state} when code in ["not_found", "timeout"] -> {{:ok, nil}, state}
      failed -> failed
    end
  end

  ## The proof

  defp await_proof(proof, session, state, deadline),
    do: until(deadline, session, state, &proof_holds(proof, session, &1), &match?({false, _state}, &1))

  # All that the proof names: what the app says of itself first, which costs least.
  defp proof_holds(proof, session, state) do
    with {true, state} <- report_holds(proof["report"], session, state), do: element_shows(Map.take(proof, @locator_fields), session, state)
  end

  defp report_holds(nil, _session, state), do: {true, state}

  defp report_holds(wanted, session, state) do
    case read_report(session, state) do
      {{:ok, report}, state} -> {Enum.all?(wanted, fn {field, value} -> said(field, report[field]) == value end), state}
      failed -> failed
    end
  end

  defp element_shows(locator, _session, state) when locator == %{}, do: {true, state}

  defp element_shows(locator, session, state) do
    with {{:ok, element}, state} <- find_visible(locator, session, state), do: {element != nil, state}
  end

  # What the app says of itself with its health; nothing for one that says nothing (yet).
  defp read_report(session, state) do
    with {{:ok, status}, state} <- session.request.("status", %{}, state), do: {{:ok, status["report"] || %{}}, state}
  end

  # What a report says of a field, as the place's proof writes it. A report may say a number where the
  # manifest, whose params are texts, says its digits. A page's path is read decoded, once: the address a
  # param went into is encoded, and the proof is not (`Places.from_document/2`).
  defp said(_field, nil), do: nil

  defp said(@path, value), do: URI.decode(value)
  defp said(_field, value), do: to_string(value)

  defp deadline(session), do: System.monotonic_time(:millisecond) + Map.get(session, :shown_within_ms, @shown_within_ms)

  ## Which place shows

  @doc """
  The places whose proof is on screen now, each with its params' values: one, or none when the app is on
  none of them. A place under an open one (its `over`) is left out, as the one on top is where the app is.
  """
  @spec showing(session(), term()) :: {{:ok, [shown()]} | answer(), term()}
  def showing(session, state) do
    with {{:ok, held}, state} <- holding(session, state) do
      covered = for {name, _values} <- held, under <- under(name, session.places), do: under
      {{:ok, for({name, values} <- held, name not in covered, do: shown(name, values))}, state}
    end
  end

  @doc "Every place whose proof holds now, those under an open one included, by name with its params' values."
  @spec holding(session(), term()) :: {{:ok, [{String.t(), map()}]} | answer(), term()}
  def holding(session, state) do
    places = session.places |> Map.values() |> Enum.sort_by(& &1.name)
    reports? = Enum.any?(places, &is_map_key(&1.proof, "report"))

    with {{:ok, report}, state} <- if(reports?, do: read_report(session, state), else: {{:ok, %{}}, state}),
         do: Enum.reduce_while(places, {{:ok, []}, state}, &add_held(&1, &2, report, session))
  end

  defp add_held(place, {{:ok, held}, state}, report, session) do
    case place_holds(place, report, session, state) do
      {{true, values}, state} -> {:cont, {{:ok, held ++ [{place.name, values}]}, state}}
      {false, state} -> {:cont, {{:ok, held}, state}}
      failed -> {:halt, failed}
    end
  end

  @doc "The places `name` is open on top of, one under the other (`over`)."
  @spec under(String.t(), %{optional(String.t()) => Places.place()}) :: [String.t()]
  def under(name, places), do: places |> under(name, []) |> Enum.reverse()

  defp under(places, name, found) do
    case places[name] do
      %{over: next} when is_binary(next) -> if next in found, do: found, else: under(places, next, [next | found])
      _on_nothing -> found
    end
  end

  defp place_holds(place, report, session, state) do
    with {:ok, said} <- match_report(place, report),
         values = place |> known_values(session) |> Map.merge(said),
         locator = place.proof |> Map.take(@locator_fields) |> Map.new(fn {field, text} -> {field, filled(text, values)} end),
         false <- Enum.any?(locator, fn {_field, text} -> Regex.match?(@param, text) end),
         {shows?, state} when is_boolean(shows?) <- element_shows(locator, session, state) do
      {if(shows?, do: {true, values}, else: false), state}
    else
      unmatched when unmatched in [:error, true] -> {false, state}
      failed -> failed
    end
  end

  defp known_values(%{name: name}, %{known: %{name: name, values: values}}), do: values
  defp known_values(_place, _session), do: %{}

  # The params a report's fields give, when every field the proof names is as it says.
  defp match_report(%{proof: %{"report" => wanted}, params: params}, report) do
    matches = Enum.map(wanted, fn {name, template} -> match_field(template, said(name, report[name]), params) end)
    if :error in matches, do: :error, else: one_value_each(for {:ok, found} <- matches, do: found)
  end

  defp match_report(_place, _report), do: {:ok, %{}}

  # A param two fields say is the same in both.
  defp one_value_each(found) do
    values = Enum.reduce(found, %{}, &Map.merge(&2, &1))
    if Enum.all?(found, &(Map.take(values, Map.keys(&1)) == &1)), do: {:ok, values}, else: :error
  end

  defp match_field(nil, nil, _params), do: {:ok, %{}}
  defp match_field(template, value, _params) when is_nil(template) or is_nil(value), do: :error

  defp match_field(template, value, params) do
    {parts, _read} =
      @param
      |> Regex.split(template, include_captures: true)
      |> Enum.map_reduce([], &field_pattern(&1, &2, params))

    case Regex.named_captures(Regex.compile!("\\A(?:" <> Enum.join(parts) <> ")\\z"), value) do
      nil -> :error
      found -> {:ok, found}
    end
  end

  # A param read before is the same value again.
  defp field_pattern(text, read, params) do
    case Regex.run(@param, text) do
      [_whole, name] when is_map_key(params, name) ->
        if name in read, do: {"\\k<#{name}>", read}, else: {"(?<#{name}>#{params[name]["pattern"]})", [name | read]}

      _literal ->
        {Regex.escape(text), read}
    end
  end

  defp filled(text, values), do: Regex.replace(@param, text, fn whole, name -> Map.get(values, name, whole) end)

  defp shown(name, values) when values == %{}, do: %{"place" => name}
  defp shown(name, values), do: %{"place" => name, "params" => values}

  ## What a failure says

  defp failed_way(destination, code, detail, session, state) do
    {shows, state} = describe_shown(destination, session, state)
    {{:error, code, "#{describe(destination)} did not open: #{detail}. #{shows}"}, state}
  end

  defp not_shown(destination, session, state) do
    {shows, state} = describe_shown(destination, session, state)
    seconds = Map.get(session, :shown_within_ms, @shown_within_ms) / 1_000
    expected = "#{describe(destination)} was opened, and #{seconds} s later its proof does not show: expected #{describe_proof(destination.proof)}."
    {{:error, "place_not_shown", "#{expected} #{shows}"}, state}
  end

  defp describe_shown(destination, session, state) do
    {places, state} = showing(session, state)
    {status, state} = session.request.("status", %{}, state)
    reported = if destination.proof["report"], do: describe_report(status), else: ""

    place =
      case places do
        {:ok, []} -> "The app is on none of its places"
        {:ok, shown} -> "The app is on #{Enum.map_join(shown, ", ", &describe/1)}"
        _not_read -> "What the app is on could not be read"
      end

    {place <> reported <> describe_http_error(status) <> ".", state}
  end

  defp describe_report({:ok, %{"report" => report}}) when is_map(report) and report != %{},
    do: "; its report says #{Jason.encode!(report)}"

  defp describe_report({:ok, _none}), do: "; it has written no report"
  defp describe_report(_not_read), do: ""

  defp describe_http_error({:ok, %{"page" => %{"http_status" => http_status, "url" => url}}}),
    do: "; its page #{url} was answered HTTP #{http_status}"

  defp describe_http_error(_no_error), do: ""

  defp describe(%{name: name, values: values}), do: describe(shown(name, values))
  defp describe(%{"place" => name, "params" => values}), do: "`#{name}` #{Jason.encode!(values)}"
  defp describe(%{"place" => name}), do: "`#{name}`"

  defp describe_proof(proof) do
    element = Map.take(proof, @locator_fields)

    [if(element != %{}, do: "the element #{Jason.encode!(element)}"), if(proof["report"], do: "the app's report to say #{Jason.encode!(proof["report"])}")]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" and ")
  end
end
