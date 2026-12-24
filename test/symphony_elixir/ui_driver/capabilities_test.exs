defmodule SymphonyElixir.UiDriver.CapabilitiesTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.UiDriver.{Capabilities, FakeAdapter, Protocol}

  @schema_path Path.expand("../../../priv/ui_driver/capabilities.schema.json", __DIR__)

  defp write(document) do
    path = Path.join(System.tmp_dir!(), "capabilities-#{System.unique_integer([:positive])}.json")
    File.write!(path, if(is_binary(document), do: document, else: Jason.encode!(document)))
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp macos_capabilities do
    FakeAdapter.capabilities(%{
      "ui_resize" => %{"status" => "limited", "limit" => "via AppleScript"},
      "ui_device" => %{"status" => "unsupported", "reason" => "a desktop has no device settings"}
    })
    |> Map.merge(%{"adapter" => "macos-appium", "requires" => %{"xcode" => "16", "accessibility-grant" => true}})
  end

  test "declares the protocol versions a session accepts" do
    assert @schema_path |> File.read!() |> Jason.decode!() |> get_in(["properties", "protocol", "enum"]) == Enum.to_list(Protocol.oldest_version()..Protocol.version())
  end

  test "loads a capabilities file" do
    # The first read of a schema: compiling the QA prompts in this process has done one already.
    :persistent_term.erase({Capabilities, :resolved})
    assert {:ok, capabilities} = Capabilities.load(write(macos_capabilities()))
    assert capabilities.adapter == "macos-appium"
    assert capabilities.protocol == Protocol.version()
    assert Capabilities.status(capabilities, "ui_look") == :supported
    assert Capabilities.status(capabilities, "ui_resize") == {:limited, "via AppleScript"}
    assert Capabilities.status(capabilities, "ui_device") == {:unsupported, "a desktop has no device settings"}
  end

  test "lists the gaps, a limited ui_resize among them" do
    {:ok, capabilities} = Capabilities.load(write(macos_capabilities()))

    assert Capabilities.gaps(capabilities) == [
             %{tool: "ui_device", status: :unsupported, reason: "a desktop has no device settings"},
             %{tool: "ui_resize", status: :limited, reason: "via AppleScript"}
           ]
  end

  test "a supported tool declared slow keeps its bound, listed among the gaps" do
    slow = FakeAdapter.capabilities(%{"ui_find" => %{"status" => "supported", "max_ms" => 300_000, "limit" => "one snapshot per read"}})
    {:ok, capabilities} = Capabilities.load(write(slow))

    assert Capabilities.status(capabilities, "ui_find") == :supported
    assert Capabilities.max_ms(capabilities, "ui_find") == 300_000
    assert Capabilities.max_ms(capabilities, "ui_look") == nil
    assert Capabilities.gaps(capabilities) == [%{tool: "ui_find", status: :limited, reason: "answers within 300000 ms: one snapshot per read"}]
  end

  test "a bound without its reason, or a reason without its bound, is invalid" do
    for declaration <- [%{"status" => "supported", "max_ms" => 1}, %{"status" => "supported", "limit" => "slow"}] do
      assert {:error, {:invalid, _problems}} = Capabilities.load(write(FakeAdapter.capabilities(%{"ui_find" => declaration})))
    end
  end

  test "names the host capabilities the adapter needs, grants among them" do
    {:ok, capabilities} = Capabilities.load(write(macos_capabilities()))
    assert Capabilities.requires(capabilities) == %{"xcode" => "16", "accessibility-grant" => true}
  end

  test "the tools Symphony builds are always supported; other names are not tools" do
    {:ok, capabilities} = Capabilities.parse(FakeAdapter.capabilities())
    assert Capabilities.status(capabilities, "ui_wait_for") == :supported
    assert Capabilities.status(capabilities, "ui_write_workspace_file") == :supported
    assert Capabilities.status(capabilities, "qa_click") == {:unsupported, "qa_click is not a QA tool"}
  end

  test "a core tool that is not supported is invalid" do
    unsupported = FakeAdapter.capabilities(%{"ui_look" => %{"status" => "unsupported", "reason" => "no pictures"}})
    assert {:error, {:invalid, ["ui_look is a core tool and must be supported"]}} = Capabilities.load(write(unsupported))

    limited = FakeAdapter.capabilities(%{"ui_find" => %{"status" => "limited", "limit" => "text only"}})
    assert {:error, {:invalid, ["ui_find is a core tool and must be supported"]}} = Capabilities.parse(limited)
  end

  test "every tool must be declared, with a reason when it is not supported" do
    missing = Map.update!(FakeAdapter.capabilities(), "tools", &Map.delete(&1, "ui_menu_bar"))
    assert {:error, {:invalid, [problem]}} = Capabilities.parse(missing)
    assert problem =~ "ui_menu_bar"

    no_reason = FakeAdapter.capabilities(%{"ui_sample" => %{"status" => "unsupported"}})
    assert {:error, {:invalid, [_ | _]}} = Capabilities.parse(no_reason)

    unknown = FakeAdapter.capabilities(%{"qa_click" => %{"status" => "supported"}})
    assert {:error, {:invalid, [_ | _]}} = Capabilities.parse(unknown)
  end

  test "refuses a file that cannot be read or is not JSON" do
    assert {:error, {:invalid, [message]}} = Capabilities.load("/nonexistent/capabilities.json")
    assert message =~ "cannot be read"
    assert {:error, {:invalid, [message]}} = Capabilities.load(write("{"))
    assert message =~ "is not JSON"
  end

  test "declares every method's tool and every variant, core first in its groups" do
    schema = @schema_path |> File.read!() |> Jason.decode!()
    assert Enum.sort(schema["properties"]["tools"]["required"]) == Enum.sort(Capabilities.declared_tools())
    assert Capabilities.core_tools() -- Capabilities.declared_tools() == []
    assert "ui_look" in Capabilities.core_tools()
    assert Capabilities.group_tools("catalog") == ["ui_catalog_draw", "ui_catalog_list", "ui_open.catalog"]
    assert Capabilities.group_tools("scroll") == ["ui_scroll.edge", "ui_scroll.lines"]
    assert Capabilities.group_tools("capture") == ~w(ui_look.crop ui_look.screen ui_look.window)
  end
end
