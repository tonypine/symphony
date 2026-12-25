defmodule SymphonyElixir.QaAgent.PlanFactsTest do
  # The facts of the app a QA plan is handed (TP-1687), read from their sources.
  use ExUnit.Case, async: true

  alias SymphonyElixir.QaAgent.PlanFacts
  alias SymphonyElixir.QaPages

  @folders for name <- ~w(director-app run-steps big many), do: {"api_fixtures", "macos/Tests/Fixtures/#{name}"}

  setup do
    worktree = Path.join(System.tmp_dir!(), "plan-facts-#{System.unique_integer([:positive])}")
    File.mkdir_p!(worktree)
    on_exit(fn -> File.rm_rf(worktree) end)
    %{worktree: worktree, fixtures: Path.join(worktree, "macos/Tests/Fixtures")}
  end

  defp write!(root, file, body \\ "{}") do
    path = Path.join(root, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, body)
  end

  test "a worktree with no fixtures says so", ctx do
    assert PlanFacts.fixtures(ctx.worktree, [{"data", "macos/Tests/Fixtures"}]) == "- Fixtures (`data`): this worktree holds no fixture directory under `macos/Tests/Fixtures`."
    assert PlanFacts.fixtures(ctx.worktree, []) == ""
  end

  test "names each launch setting the app declares with its values, or that it has none, the sizes of its window, and what data a brief may need" do
    folder = %{description: "The data", values: nil, pattern: nil, directory: "fixtures", effect: nil}
    look = %{folder | description: "The look", directory: nil, values: %{"dark" => [], "light" => []}}

    assert PlanFacts.opening(%{launch_settings: %{"data" => folder, "look" => look}, window_sizes: "`phone` (390×844 px)"}) ==
             "- Launch settings the app declares, the only ones `{{tool:ui_start_app}}` takes in its `settings` and a brief's `launch` names:\n" <>
               "  - `data`: The data (the name of a folder under `fixtures`)\n  - `look`: The look (one of `dark`, `light`)\n- Its window: `phone` (390×844 px)"

    assert PlanFacts.opening(%{launch_settings: %{}, window_sizes: nil}) ==
             "- Launch settings: the app declares none. Start it without `settings`; a brief's `launch` names none."

    effect = %{env: %{}, arguments: [], route: nil, local_storage: %{}}
    appearance = %{look | description: "Light or dark, as the reader chose it", values: %{"light" => effect, "dark" => %{effect | local_storage: %{"theme" => "dark"}}}}
    assert PlanFacts.opening(%{launch_settings: %{"appearance" => appearance}, window_sizes: nil}) =~ "\n  - `appearance`: Light or dark, as the reader chose it (one of `dark`, `light`)"

    assert PlanFacts.needs(%{"data" => folder}) =~ ~s({"kind": "fixture_page")
    assert PlanFacts.needs(%{"environment" => look}) =~ ~s({"kind": "server"})
    assert PlanFacts.needs(%{"look" => look}) == ""
  end

  test "lists a directory of directories as one fixture per child, and any other directory as one, with their files", ctx do
    write!(ctx.fixtures, "director-app/home/api/v1/state.json")
    write!(ctx.fixtures, "director-app/home/api/v1/home.json")
    write!(ctx.fixtures, "director-app/home/config/symphony.yml")
    write!(ctx.fixtures, "director-app/home/.hidden")
    File.mkdir_p!(Path.join(ctx.fixtures, "director-app/empty"))
    write!(ctx.fixtures, "director-app/_base/api/v1/inbox.json")
    write!(ctx.fixtures, "run-steps/events.json")
    write!(ctx.fixtures, "run-steps/artifacts/tr-1.ndjson")
    write!(ctx.fixtures, ".DS_Store")

    facts = PlanFacts.fixtures(ctx.worktree, @folders)

    assert facts =~ "such as `macos/Tests/Fixtures/director-app/empty`"
    assert facts =~ "\n  - macos/Tests/Fixtures/director-app/empty: no files\n"
    assert facts =~ "\n  - macos/Tests/Fixtures/director-app/home: api/v1/: home.json, state.json; config/: symphony.yml\n"
    assert facts =~ "\n  - macos/Tests/Fixtures/run-steps: events.json; artifacts/: tr-1.ndjson"
    refute facts =~ "hidden"
    refute facts =~ "DS_Store"
    # The shared base every fixture of the set falls back to is no fixture of its own.
    refute facts =~ "_base"
  end

  test "names how many files it leaves out of a large fixture, and cuts the list to a bounded size", ctx do
    for n <- 1..45, do: write!(ctx.fixtures, "big/file-#{String.pad_leading(to_string(n), 2, "0")}.json")

    assert PlanFacts.fixtures(ctx.worktree, @folders) =~
             "file-40.json; and 5 more"

    for state <- 1..200, do: write!(ctx.fixtures, "many/state-#{state}/api/v1/#{String.duplicate("x", 120)}.json")
    facts = PlanFacts.fixtures(ctx.worktree, @folders)
    assert String.ends_with?(facts, "\n  …")
    assert byte_size(facts) < 24_100
  end

  test "lists the pages the app opens on, and the ticket page" do
    assert PlanFacts.pages() =~ QaPages.listing()
    assert PlanFacts.pages() =~ "a ticket's page, by its identifier"
  end

  test "lists the Gallery's entries as its listing gives them, or why it has none" do
    listing = %{
      "entries" => [%{"id" => "button", "kind" => "component", "variations" => ["button-primary", "button-plain"]}, %{"id" => "home"}, "odd"]
    }

    assert PlanFacts.gallery({:ok, listing}) ==
             "- The Component Gallery's entries, as the built app's gallery lists them:\n" <>
               "  - button (component): button-primary, button-plain\n  - home\n  - \"odd\""

    assert PlanFacts.gallery(:no_catalog) == ""
    assert PlanFacts.gallery({:ok, %{"entries" => []}}) == "- The Component Gallery: the built app's gallery lists no entry."
    assert PlanFacts.gallery({:error, {:qa_tool, "qa_no_build", "Run qa_build first."}}) =~ "(qa_no_build: Run qa_build first.)"
    assert PlanFacts.gallery({:error, :timeout}) =~ "could not be listed (it took longer than its time limit)"

    many = %{"entries" => for(n <- 1..400, do: %{"id" => "entry-#{n}", "variations" => ["entry-#{n}-a"]})}
    assert byte_size(PlanFacts.gallery({:ok, many})) < 8_100
  end
end
