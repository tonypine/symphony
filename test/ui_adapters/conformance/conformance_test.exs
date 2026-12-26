defmodule SymphonyElixir.UiAdapters.ConformanceTest do
  # The conformance suite against the adapter `mix ui_adapters.conformance <adapter>` names. It
  # runs in order (the task passes `--seed 0`): the core verbs, each group, then the error
  # semantics.
  use ExUnit.Case, async: false

  alias SymphonyElixir.UiAdapterConformance, as: Cases

  @moduletag :ui_adapter_conformance
  @moduletag timeout: 600_000

  # One adapter process for the module's cases, each starting its own app session on it.
  setup_all do
    context = Cases.share_adapter(Cases.context_from_environment())
    on_exit(fn -> Cases.close_adapter(context) end)
    %{context: context}
  end

  test("core verbs", %{context: context}, do: Cases.core_verbs(context))
  test("test ids are read from the target's test id attribute", %{context: context}, do: Cases.test_id_attribute(context))
  test("a find reaches an element after more than 1,000 siblings", %{context: context}, do: Cases.crowd(context))
  test("a find matches a whole name or test id, and a text the element contains", %{context: context}, do: Cases.exact_match(context))
  test("a broad find describes the find limit's first elements, quickly", %{context: context}, do: Cases.find_limit(context))

  for group <- Cases.groups() do
    test("group #{group}", %{context: context}, do: Cases.group(context, unquote(group)))
  end

  for tool <- Cases.tool_cases() do
    test("tool #{tool}", %{context: context}, do: Cases.tool_case(context, unquote(tool)))
  end

  test("pixels: an element's frame is where it shows in the screenshot", %{context: context}, do: Cases.pixels(context))
  test("places: each opens by name and its proof is its own", %{context: context}, do: Cases.places(context))
  test("places: one that does not show says what was expected and what shows", %{context: context}, do: Cases.place_not_shown(context))
  test("a name nothing matches is answered with the nearest on the screen", %{context: context}, do: Cases.nearest_names(context))
  test("an action says whether the screen changed", %{context: context}, do: Cases.tells_changes(context))
  test("an element says the optional fields it has", %{context: context}, do: Cases.optional_fields(context))
  test("an action that leaves the page says where it leads, and back where it landed", %{context: context}, do: Cases.page_led_to(context))
  test("a scroll with no target scrolls the page", %{context: context}, do: Cases.page_scroll(context))
  test("an element the app builds again is acted on as it is now", %{context: context}, do: Cases.rebuilt_element(context))
  test("a click that opens a menu or a modal dialog answers", %{context: context}, do: Cases.click_opens(context))
  test("a control that holds a choice reads what is chosen", %{context: context}, do: Cases.chosen_value(context))
  test("error semantics: a stale handle after a view change", %{context: context}, do: Cases.stale_handle(context))
  test("error semantics: a bounded timeout", %{context: context}, do: Cases.bounded_timeout(context))
  test("error semantics: every declared gap answers gap", %{context: context}, do: Cases.declared_gaps(context))
end
