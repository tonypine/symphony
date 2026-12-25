defmodule SymphonyElixir.UiDriver.ProtocolTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.UiDriver.{Capabilities, Element, Protocol}

  @priv Path.expand("../../../priv", __DIR__)

  # Every tool the retired browser MCP, @playwright/mcp@0.0.83 started with its default
  # capabilities (no --caps), offered the QA agent, as that release's README lists them. Fixed
  # here, so a tool the mapping leaves out fails the test.
  @playwright_mcp_tools ~w(browser_click browser_close browser_console_messages browser_drag browser_drop
                           browser_emulate_media browser_evaluate browser_file_upload browser_fill_form browser_find
                           browser_handle_dialog browser_hover browser_navigate browser_navigate_back
                           browser_network_request browser_network_requests browser_press_key browser_resize
                           browser_run_code_unsafe browser_select_option browser_snapshot browser_take_screenshot
                           browser_type browser_wait_for browser_tabs)

  # The retired Android driver's tools (`SymphonyElixir.QaAndroid.Driver`, deleted with it).
  @mac_driver_tools ~w(qa_build qa_launch_app qa_quit_app qa_screenshot qa_ax_tree qa_ax_press qa_ax_set_value qa_ax_select qa_click qa_key) ++
                      ~w(qa_hover qa_context_menu qa_scroll qa_resize_window qa_check_app qa_put_file qa_put_checkout qa_api_requests qa_open_status_menu) ++
                      ~w(qa_sample qa_build_release_pair qa_relaunched_app qa_update_feed qa_gallery qa_gallery_open) ++
                      ~w(qa_drag qa_crop qa_measure qa_wait_check qa_elements qa_scroll_to qa_measure_elements)

  @android_driver_tools ~w(qa_android_install qa_android_launch qa_android_stop qa_android_screenshot
                           qa_android_ui_tree qa_android_tap qa_android_type qa_android_key qa_android_rotate
                           qa_android_dark_mode qa_android_font_scale qa_android_put_file)

  @element %{
    "role" => "button",
    "name" => "Save",
    "states" => ["enabled"],
    "frame" => %{"x" => 1, "y" => 2, "width" => 3, "height" => 4},
    "handle" => "h1"
  }

  # Version 8 takes a scroll's distance in `by`.
  # Version 7 opens what a request names, says what the app says of itself, and whether an action changed
  # the screen; 6 switches the appearance under the running app and says which it was in, and lists and draws a
  # catalog with no app started; 5 draws a list of catalog entries in one call, where 4 drew one; 4 speaks layout px,
  # density apart, and takes a target on every look; 3 speaks pixels and uploads to
  # Downloads; 2 spoke points and had put_file; 1 had no find limit.
  test "speaks version 8 and accepts it alone" do
    assert Protocol.version() == 8
    assert Protocol.oldest_version() == 8
    assert Protocol.accepts?(8)
    refute Protocol.accepts?(7)
    refute Protocol.accepts?(9)
    refute Protocol.accepts?("2")
  end

  test "names the methods, their tools and groups, and the variants" do
    assert Protocol.handshake() == "hello"

    assert Protocol.methods() ==
             Enum.sort(
               ~w(start stop status open look find click type key scroll read drag hover context_menu resize appearance) ++
                 ~w(device catalog_list catalog_draw requests logs relaunch install update_feed menu_bar sample) ++
                 ~w(upload dialog select tabs)
             )

    assert Protocol.tool("start") == "ui_start_app"
    assert Protocol.group("click") == "core"
    assert Protocol.group("drag") == "pointer"
    assert hd(Protocol.groups()) == "core"
    assert "capture" in Protocol.groups()
    assert Protocol.variants()["ui_look.crop"] == %{method: "look", param: "target", value: "crop", group: "capture"}
    assert Protocol.variants()["ui_scroll.edge"] == %{method: "scroll", param: "to", value: nil, group: "scroll"}
    assert Protocol.variants()["ui_install.feed"] == %{method: "install", param: "feed", value: nil, group: "lifecycle"}
    assert Protocol.variants()["ui_open.back"] == %{method: "open", param: "back", value: nil, group: "navigation"}
    assert Protocol.variants()["ui_appearance.reduced_motion"] == %{method: "appearance", param: "reduced_motion", value: nil, group: "window"}
    assert Protocol.group("upload") == "files"
    refute Enum.any?(Protocol.methods(), &(Protocol.tool(&1) in Capabilities.runner_tools()))
  end

  test "has a closed list of error codes, each with its number" do
    assert Protocol.error_codes() == Enum.sort(~w(stale not_found timeout gap environment_fault app_crashed not_shown invalid_params adapter_fault)a)
    assert Protocol.error_number(:stale) == -32_001
    assert Protocol.error_number(:invalid_params) == -32_602
  end

  test "encodes a request as one JSON-RPC line" do
    line = Protocol.encode_request(7, "find", %{"test_id" => "save"})
    assert String.ends_with?(line, "\n")
    assert Jason.decode!(line) == %{"jsonrpc" => "2.0", "id" => 7, "method" => "find", "params" => %{"test_id" => "save"}}
  end

  test "encodes the cancel of a request as one JSON-RPC notification line, with no id of its own" do
    line = Protocol.encode_cancel(7)
    assert String.ends_with?(line, "\n")
    assert Jason.decode!(line) == %{"jsonrpc" => "2.0", "method" => "$/cancel", "params" => %{"id" => 7}}
  end

  describe "decode_frame/1" do
    test "reads a result" do
      assert {:ok, {:result, 3, %{"state" => "running"}}} = Protocol.decode_frame(~s({"jsonrpc":"2.0","id":3,"result":{"state":"running"}}))
    end

    test "reads an error's code and detail, and the grant it names" do
      line = frame(%{"code" => -32_005, "message" => "environment_fault", "data" => %{"detail" => "no Accessibility", "grant" => "accessibility-grant"}})
      assert {:ok, {:error, 4, %{code: :environment_fault, detail: "no Accessibility", grant: "accessibility-grant"}}} = Protocol.decode_frame(line)
    end

    test "keeps the message when the data has no detail, and drops other data" do
      line = frame(%{"code" => -32_001, "message" => "stale", "data" => %{"vendor_id" => "x"}})
      assert {:ok, {:error, 4, error}} = Protocol.decode_frame(line)
      assert error == %{code: :stale, detail: "stale"}
      assert {:ok, {:error, 4, %{code: :gap}}} = Protocol.decode_frame(frame(%{"code" => -32_004, "message" => "gap"}))
    end

    test "makes an error number outside the list an adapter fault naming it" do
      assert {:ok, {:error, 4, %{code: :adapter_fault, detail: "unknown error number -32601: Method not found"}}} =
               Protocol.decode_frame(frame(%{"code" => -32_601, "message" => "Method not found"}))
    end

    test "reads how a relayed adapter ended, as its host agent says" do
      line = ~s({"jsonrpc":"2.0","method":"$/ended","params":{"status":"exited with status 1","stderr":"Error: EACCES"}})
      assert {:ok, {:ended, %{status: "exited with status 1", stderr: "Error: EACCES", input_ended: nil}}} = Protocol.decode_frame(line)
      newer = ~s({"jsonrpc":"2.0","method":"$/ended","params":{"status":"exited with status 0","stderr":"","input_ended":true}})
      assert {:ok, {:ended, %{status: "exited with status 0", stderr: "", input_ended: true}}} = Protocol.decode_frame(newer)
      assert {:error, "not a JSON-RPC response: " <> _} = Protocol.decode_frame(~s({"jsonrpc":"2.0","method":"$/ended","params":{"status":1}}))
    end

    test "refuses what is not a response" do
      assert {:error, "not JSON: " <> _} = Protocol.decode_frame("oops")
      assert {:error, "not a JSON-RPC response: " <> _} = Protocol.decode_frame(~s({"jsonrpc":"2.0","method":"log"}))
    end
  end

  defp frame(error), do: Jason.encode!(%{"jsonrpc" => "2.0", "id" => 4, "error" => error})

  describe "validation" do
    test "accepts params and results that match their definitions" do
      assert :ok = Protocol.validate_params("click", %{"target" => %{"handle" => "h1"}})
      assert :ok = Protocol.validate_params("hello", %{"protocol" => 1})
      assert :ok = Protocol.validate_result("find", %{"elements" => [@element]})

      assert :ok =
               Protocol.validate_result("look", %{
                 "picture" => "looks/1.png",
                 "picture_size" => %{"width" => 20, "height" => 20},
                 "pixel_density" => 2,
                 "frame" => @element["frame"],
                 "tree" => @element
               })
    end

    test "refuses a vendor field, a platform role, an empty find and a picture outside the evidence folder" do
      assert {:error, [_ | _]} = Protocol.validate_result("find", %{"elements" => [Map.put(@element, "appium_id", "x")]})
      assert {:error, [_ | _]} = Protocol.validate_result("find", %{"elements" => [Map.put(@element, "role", "AXButton")]})
      assert {:error, [_ | _]} = Protocol.validate_result("find", %{"elements" => []})
      look = %{"picture_size" => %{"width" => 20, "height" => 20}, "pixel_density" => 2, "frame" => @element["frame"], "tree" => @element}
      assert {:error, [_ | _]} = Protocol.validate_result("look", Map.put(look, "picture", "/tmp/1.png"))
      assert {:error, [_ | _]} = Protocol.validate_result("look", Map.put(look, "picture", "../1.png"))
    end

    test "bounds a find's elements, and says with more that others matched" do
      assert Protocol.find_limit() == 20
      limited = List.duplicate(@element, Protocol.find_limit())
      assert :ok = Protocol.validate_result("find", %{"elements" => limited, "more" => true})
      assert {:error, [_ | _]} = Protocol.validate_result("find", %{"elements" => [@element | limited]})
    end

    test "a look names its target, and gives a region with the target crop alone" do
      region = %{"x" => 0, "y" => 0, "width" => 10, "height" => 10}
      assert :ok = Protocol.validate_params("look", %{"target" => "window"})
      assert :ok = Protocol.validate_params("look", %{"target" => "screen", "depth" => 4, "preview" => true})
      assert {:error, [_ | _]} = Protocol.validate_params("look", %{"target" => "window", "preview" => "small"})
      assert :ok = Protocol.validate_params("look", %{"target" => "crop", "crop" => region})

      for refused <- [%{}, %{"crop" => region}, %{"target" => "crop"}, %{"target" => "window", "crop" => region}, %{"target" => "page"}] do
        assert {:error, [_ | _]} = Protocol.validate_params("look", refused), "#{inspect(refused)} was taken"
      end

      assert Protocol.asked_variants("look", %{"target" => "window", "app_report" => true}) == ["ui_look.app_report", "ui_look.window"]
      assert Protocol.asked_variants("appearance", %{"mode" => "dark", "reduced_motion" => false}) == []
    end

    test "refuses a value outside a closed list with the value and the list, wherever the list is" do
      refusal = fn method, params -> method |> Protocol.validate_params(params) |> elem(1) end
      press = %{"key" => "a", "modifiers" => ["shift", "hyper"]}
      entry = %{"component" => "Button", "state" => "default", "appearance" => "sepia"}

      assert refusal.("appearance", %{"mode" => "sepia"}) == [~s|#/mode: "sepia" is not one of light, dark|]
      assert refusal.("key", press) == [~s|#/modifiers/1: "hyper" is not one of shift, control, alt, meta, control_or_meta|]
      # In one of several shapes, when it is all that is wrong with the shape given.
      assert refusal.("open", entry) == [~s|#/appearance: "sepia" is not one of light, dark|]
      assert refusal.("scroll", %{"target" => %{"handle" => "h1"}, "to" => "left"}) == [~s|#/to: "left" is not one of top, bottom|]
    end

    test "refuses data that fits none of several shapes with what keeps it from the nearest" do
      refusal = fn method, params -> method |> Protocol.validate_params(params) |> elem(1) end
      entry = %{"component" => "Button", "appearance" => "dark"}

      assert refusal.("open", entry) == ["#: Required property state was not present."]
      assert refusal.("click", %{"target" => %{"point" => 3}}) == ["#/target/point: Type mismatch. Expected Object but got Integer."]
      assert refusal.("scroll", %{"target" => %{"handle" => "h1"}, "by" => %{"x" => "200"}}) == ["#/by/x: Type mismatch. Expected Number but got String."]
      # As near to one shape as to another: each is said, once.
      assert refusal.("click", %{"target" => 9.51}) == ["#/target: Type mismatch. Expected Object but got Number."]
      assert ["#: Required property location was not present. Or #: Required property request" <> _] = refusal.("open", %{})
    end

    test "names an element by the listed role a web page's own role name is shown under, wherever a call names one" do
      asked = %{"role" => "radio", "name" => "Share", "within" => "1.2"}
      assert Protocol.with_listed_roles(asked) == %{asked | "role" => "other"}
      assert Protocol.with_listed_roles(%{"target" => %{"role" => "img"}}) == %{"target" => %{"role" => "image"}}
      assert Protocol.with_listed_roles(%{"role" => "tooltip"}) == %{"role" => "other"}
      assert Protocol.with_listed_roles(%{"role" => "pane"}) == %{"role" => "pane"}
      assert Protocol.with_listed_roles(nil) == nil
    end

    test "refuses a role outside the list with the roles, and the one to use for a landmark or none of them" do
      assert {:error, [refusal]} = Protocol.validate_params("find", %{"role" => "banner"})
      assert refusal =~ ~s|#/role: "banner" is not one of button, link, |
      assert refusal =~ "window, other. A landmark (banner, navigation, main, "
      assert refusal =~ "is a group, and an element with none of these roles is other"
      element = %{@element | "role" => "AXButton"}
      assert {:error, [~s|#/elements/0/role: "AXButton" is not one of button, | <> _]} = Protocol.validate_result("find", %{"elements" => [element]})
    end

    test "refuses a find with no locator and a method the protocol lacks" do
      assert {:error, ["#: " <> _]} = Protocol.validate_params("find", %{"within" => "h1"})
      assert {:error, ["ui_wait_for is not a method of the protocol"]} = Protocol.validate_params("ui_wait_for", %{})
    end
  end

  test "the schema's roles and states are the element model's" do
    schema = @priv |> Path.join("ui_driver/protocol.schema.json") |> File.read!() |> Jason.decode!()
    assert schema["definitions"]["role"]["enum"] == Enum.map(Element.roles(), &Atom.to_string/1)
    assert schema["definitions"]["state"]["enum"] == Enum.map(Element.states(), &Atom.to_string/1)
  end

  describe "tool mapping" do
    setup do
      %{"tools" => tools, "retired_without_replacement" => retired} = @priv |> Path.join("ui_driver/tool_mapping.json") |> File.read!() |> Jason.decode!()
      %{mapping: Map.new(tools, &{&1["old"], &1}), retired: Map.new(retired, &{&1["old"], &1["reason"]})}
    end

    test "maps every tool of the old drivers and the retired browser MCP to a ui_* tool", %{mapping: mapping, retired: retired} do
      browser_tools = @playwright_mcp_tools -- Map.keys(retired)
      old_tools = @mac_driver_tools ++ @android_driver_tools ++ browser_tools
      new_tools = Enum.map(Protocol.methods(), &Protocol.tool/1) ++ Capabilities.runner_tools()

      for old <- old_tools do
        assert %{"new" => new, "retires_with" => adapter} = mapping[old], "#{old} has no replacement in tool_mapping.json"
        assert new in new_tools, "#{old} maps to #{inspect(new)}, not a ui_* tool"
        assert adapter in ~w(web-playwright macos-appium android-appium)
      end
    end

    # The web playbook's pass runs on a host: it names the ui_* tools the runner serves, never the
    # retired browser MCP's.
    test "the web playbook names only ui_* tools" do
      web = File.read!(Path.join(@priv, "qa_playbooks/web.md"))
      new_tools = Enum.map(Protocol.methods(), &Protocol.tool/1) ++ Capabilities.runner_tools()
      refute web =~ "browser_"

      # A playbook names a tool by its marker, which the pass's prompt fills with the name its harness calls.
      refute web =~ ~r/`ui_[a-z_]+`/
      named = ~r/\{\{tool:(ui_[a-z_]+)\}\}/ |> Regex.scan(web, capture: :all_but_first) |> List.flatten() |> Enum.uniq()
      assert "ui_start_app" in named
      assert named -- new_tools == []
    end

    test "a browser MCP tool retires without a replacement only with the reason QA has no use for it", %{mapping: mapping, retired: retired} do
      for {old, reason} <- retired do
        assert old in @playwright_mcp_tools, "#{old} is not a tool of the retired browser MCP"
        refute Map.has_key?(mapping, old), "#{old} is both mapped and retired without a replacement"
        assert is_binary(reason) and String.trim(reason) != "", "#{old} retires without a reason"
      end

      browser_rows = for "browser_" <> _ = old <- Map.keys(mapping), do: old
      assert browser_rows -- @playwright_mcp_tools == [], "the mapping names browser tools the MCP never offered"
    end

    test "names only variants the protocol has", %{mapping: mapping} do
      for %{"with" => "ui_" <> _ = variant, "new" => new} <- Map.values(mapping) do
        assert %{method: method} = Protocol.variants()[variant]
        assert Protocol.tool(method) == new
      end
    end
  end
end
