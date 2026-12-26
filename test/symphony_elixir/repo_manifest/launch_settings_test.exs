defmodule SymphonyElixir.RepoManifest.LaunchSettingsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest.LaunchSettings
  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.RepoManifest.Product.Ui

  setup do
    root = Path.join(System.tmp_dir!(), "launch-settings-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "fixtures/busy"))
    File.write!(Path.join(root, "fixtures/notes.txt"), "")
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root}
  end

  defp effect(fields \\ %{}), do: Map.merge(%{env: %{}, arguments: [], route: nil, local_storage: %{}}, fields)

  defp product(settings), do: %Product{name: "App", kind: :frontend, platform: :macos, ui: %Ui{target: %{bundle_id: "dev.app"}, launch_settings: settings}}

  defp closed(description, values), do: %{description: description, values: values, pattern: nil, directory: nil, effect: nil}

  defp app do
    product(%{
      "environment" => closed("Which API", %{"fixture" => effect(), "live" => effect(%{env: %{"URL" => "http://live"}})}),
      "fixtures" => %{description: "The fixtures", values: nil, pattern: nil, directory: "fixtures", effect: effect(%{env: %{"FIXTURES" => "{value}"}})},
      "ticket" => %{description: "A ticket's page", values: nil, pattern: "[A-Z]+-[0-9]+", directory: nil, effect: effect(%{arguments: ["--ticket", "{value}"]})},
      "page" => closed("A page", %{"home" => effect(%{route: "/"}), "tickets" => effect(%{route: "/tickets"})}),
      "url" => closed("Another URL", %{"other" => effect(%{env: %{"URL" => "http://other"}})}),
      "start" => closed("Another route", %{"new" => effect(%{route: "/new"})})
    })
  end

  test "picks resolve to what they set, applied in their names' order", %{root: root} do
    assert {:ok, %{env: %{"URL" => "http://live", "FIXTURES" => "fixtures/busy"}, arguments: ["--ticket", "TP-12"], route: "/tickets"}} =
             LaunchSettings.resolve(app(), %{"environment" => "live", "fixtures" => "busy", "ticket" => "TP-12", "page" => "tickets"}, root)

    assert {:ok, %{env: %{}, arguments: [], route: nil, local_storage: %{}}} = LaunchSettings.resolve(app(), %{}, root)
    assert {:ok, %{env: %{"URL" => "http://live"}}} = LaunchSettings.resolve(app(), %{"environment" => "live", "url" => "other"} |> Map.delete("url"), root)
  end

  test "a value the setting does not allow is refused with what it takes", %{root: root} do
    assert {:error, "environment takes `fixture`, `live`, not `staging`"} = LaunchSettings.resolve(app(), %{"environment" => "staging"}, root)
    assert {:error, "ticket takes a value matching `[A-Z]+-[0-9]+`, not `TP-12; rm`"} = LaunchSettings.resolve(app(), %{"ticket" => "TP-12; rm"}, root)
    assert {:error, "fixtures takes the name of a folder under `fixtures`, and `notes.txt` is not one"} = LaunchSettings.resolve(app(), %{"fixtures" => "notes.txt"}, root)
    assert {:error, "fixtures takes the name of a folder under `fixtures`, and `../fixtures` is not one"} = LaunchSettings.resolve(app(), %{"fixtures" => "../fixtures"}, root)
    assert {:error, "ticket's value must be a string"} = LaunchSettings.resolve(app(), %{"ticket" => 12}, root)
    assert {:error, "speed is not a launch setting of App: it takes `environment`, `fixtures`, `page`, `start`, `ticket`, `url`"} = LaunchSettings.resolve(app(), %{"speed" => "x"}, root)

    assert {:error, "App declares no launch settings (ui.launch_settings in .symphony/manifest.yml): start it without settings"} =
             LaunchSettings.resolve(product(%{}), %{"speed" => "x"}, root)
  end

  test "a fixture folder named by its path in the repository is the setting's value by its name, and the directory itself is left to the app" do
    assert LaunchSettings.directories(app()) == ["fixtures"]
    assert LaunchSettings.with_folder_names(app(), %{"fixtures" => "fixtures/busy", "ticket" => "TP-1"}) == %{"fixtures" => "busy", "ticket" => "TP-1"}
    assert LaunchSettings.with_folder_names(app(), %{"fixtures" => "fixtures"}) == %{}
    assert LaunchSettings.with_folder_names(app(), %{"fixtures" => "busy"}) == %{"fixtures" => "busy"}
  end

  test "two settings that set one variable differently, or two routes, are refused", %{root: root} do
    assert {:error, "url sets URL, which another setting picked sets to another value"} = LaunchSettings.resolve(app(), %{"environment" => "live", "url" => "other"}, root)
    assert {:error, "start sets the start route, which another setting picked sets already"} = LaunchSettings.resolve(app(), %{"page" => "home", "start" => "new"}, root)
  end

  test "what a page's local storage holds is set as a variable is, each key once", %{root: root} do
    stores = fn stored -> effect(%{local_storage: stored}) end

    app =
      product(%{
        "language" => %{description: "Language", values: nil, pattern: "[a-z]+", directory: nil, effect: stores.(%{"language" => "{value}"})},
        "reader" => closed("Who reads", %{"new" => stores.(%{}), "back" => stores.(%{"language" => "pt", "visits" => "2"})})
      })

    assert {:ok, %{local_storage: %{"language" => "pt", "visits" => "2"}}} = LaunchSettings.resolve(app, %{"language" => "pt", "reader" => "back"}, root)
    assert {:error, "reader stores language, which another setting picked stores with another value"} = LaunchSettings.resolve(app, %{"language" => "en", "reader" => "back"}, root)
  end

  test "an appearance kept in the page's storage is what each value stores, and no key only the other stores", %{root: root} do
    stored = product(%{"appearance" => closed("Light or dark", %{"light" => effect(), "dark" => effect(%{route: "/dark", local_storage: %{"theme" => "dark"}})})})
    assert LaunchSettings.stores_appearance?(stored)
    assert LaunchSettings.get_appearance_storage(stored, "dark") == %{"theme" => "dark"}
    assert LaunchSettings.get_appearance_storage(stored, "light") == %{"theme" => nil}
    assert LaunchSettings.get_appearance_storage(stored, "sepia") == nil

    for {held, mode} <- [{%{}, "light"}, {%{"theme" => nil}, "light"}, {%{"theme" => "dark"}, "dark"}, {%{"theme" => "sepia"}, nil}],
        do: assert(LaunchSettings.find_stored_appearance(stored, held) == mode)

    # At the start it is stored too, and nothing else it sets reaches the app.
    assert LaunchSettings.resolve(stored, %{"appearance" => "dark"}, root) == {:ok, effect(%{local_storage: %{"theme" => "dark"}})}

    for system <- [%{"appearance" => closed("Light or dark", %{"light" => effect(), "dark" => effect()})}, %{}] do
      refute LaunchSettings.stores_appearance?(product(system))
      assert LaunchSettings.get_appearance_storage(product(system), "dark") == nil
    end
  end

  test "describe and list give each setting with what it takes, and list which a start must name; values lists a closed one's" do
    assert LaunchSettings.describe(app()) == [
             "`environment`: Which API (one of `fixture`, `live`)",
             "`fixtures`: The fixtures (the name of a folder under `fixtures`)",
             "`page`: A page (one of `home`, `tickets`)",
             "`start`: Another route (one of `new`)",
             "`ticket`: A ticket's page (a value matching `[A-Z]+-[0-9]+`)",
             "`url`: Another URL (one of `other`)"
           ]

    appearance = closed("Light or dark", %{"light" => effect(), "dark" => effect()})
    named = product(%{"appearance" => appearance, "page" => closed("A page", %{"home" => effect(%{route: "/"})})})

    assert LaunchSettings.list(named) == [
             %{"name" => "appearance", "description" => "Light or dark", "takes" => "one of `dark`, `light`", "required" => true},
             %{"name" => "page", "description" => "A page", "takes" => "one of `home`", "required" => false}
           ]

    assert LaunchSettings.list(%Product{name: "Lib", kind: :library}) == []

    assert LaunchSettings.values(app(), "page") == ["home", "tickets"]
    assert LaunchSettings.values(app(), "ticket") == []
    assert LaunchSettings.describe(%Product{name: "Lib", kind: :library}) == []
  end
end
