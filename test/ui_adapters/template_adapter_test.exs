defmodule SymphonyElixir.UiAdapters.TemplateAdapterTest do
  # The template adapter (adapters/_template) through the real port the QA tools use: it answers
  # hello and its declared gaps, and the conformance suite fails it on the core verbs, which it has
  # not written. An empty adapter never passes.
  use ExUnit.Case, async: true

  alias SymphonyElixir.UiAdapterConformance, as: Cases
  alias SymphonyElixir.UiDriver.{Adapter, Capabilities, Session}

  @folder Path.expand("../../adapters/_template", __DIR__)

  setup do
    evidence_directory = Path.join(System.tmp_dir!(), "ui-template-evidence-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(evidence_directory) end)
    {:ok, capabilities} = Capabilities.load(Adapter.capabilities_path(@folder))
    {:ok, fixture} = Adapter.fixture(@folder, Adapter.default_fixture())

    %{
      context: %{
        adapter: "platform-tool",
        platform: "web",
        connect: Adapter.connect(@folder, evidence_directory),
        fixture: fixture,
        capabilities: capabilities,
        evidence_directory: evidence_directory
      }
    }
  end

  test "the template passes hello with its capabilities.json", %{context: context} do
    {:ok, session} = Session.open(context.connect)

    assert %{adapter: "platform-tool", capabilities: capabilities} = Session.hello(session)
    assert capabilities == context.capabilities
    Session.close(session)
  end

  test "the template fails conformance on the core verbs", %{context: context} do
    error = assert_raise ExUnit.AssertionError, fn -> Cases.core_verbs(context) end
    assert error.message =~ "start"
    assert error.message =~ "is not written yet"
  end

  test "the template answers gap for every tool it declares unsupported", %{context: context} do
    {:ok, session} = Session.open(context.connect)
    unsupported = for %{tool: tool, status: :unsupported} <- Capabilities.gaps(context.capabilities), do: tool

    assert unsupported == Enum.sort(Capabilities.declared_tools() -- Capabilities.core_tools())

    for {method, params} <- [
          {"drag", %{"from" => %{"point" => %{"x" => 0, "y" => 0}}, "to" => %{"point" => %{"x" => 1, "y" => 1}}}},
          {"look", %{"target" => "crop", "crop" => %{"x" => 0, "y" => 0, "width" => 10, "height" => 10}}},
          {"open", %{"component" => "Button", "state" => "default", "appearance" => "dark"}},
          {"requests", %{}}
        ] do
      assert {:error, %{code: :gap, detail: "not written yet"}} = Session.call(session, method, params, 5_000)
    end

    Session.close(session)
  end
end
