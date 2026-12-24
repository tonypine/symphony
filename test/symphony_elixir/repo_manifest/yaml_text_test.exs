defmodule SymphonyElixir.RepoManifest.YamlTextTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest.YamlText

  @text """
  # The head of the file.
  version: 7

  toolchain:
    host: linux # the default
    runtimes:
      # Pinned as CI pins it.
      node: "22"
      "go": "1.26"
    tests:
      # The unit tests.
      - name: unit
        test_files: ["test/**"]
        # Fails on a gap.
        run: mix test {files}
        when:
          - lib/**
          - config/**
        source: Makefile
        # The end of unit.

      # The script's.
      - name: script
        run: sh a.sh
        source: Makefile
    # After the tests.

  # The last section.
  actions: []
  # The end.
  """

  defp rewrite(text, update) do
    {:ok, document} = YamlElixir.read_from_string(text)
    YamlText.rewrite(text, update.(document))
  end

  defp update_test(document, index, update), do: update_in(document, ["toolchain", "tests", Access.at(index)], update)
  defp add_test(document, test), do: update_in(document, ["toolchain", "tests"], &((&1 || []) ++ [test]))

  test "the same document leaves the text as it was" do
    assert rewrite(@text, & &1) == {:ok, @text}
  end

  test "a new item goes after the last, its fields in the manifest's order, and texts quoted when they need it" do
    test = %{
      "source" => "Makefile a: b",
      "name" => "e2e",
      "run" => "pnpm exec playwright test {files}",
      "test_files" => ["e2e/**", "smoke"],
      "coverage" => true,
      "env" => %{"PORT" => "8080", "MODE" => "true"},
      "before" => [%{"source" => "s", "run" => "pnpm seed"}],
      "secrets" => []
    }

    assert {:ok, text} = rewrite(@text, &add_test(&1, test))

    added = """
        - name: e2e
          test_files: ["e2e/**", smoke]
          run: pnpm exec playwright test {files}
          before:
            - run: pnpm seed
              source: s
          coverage: true
          env:
            MODE: "true"
            PORT: "8080"
          secrets: []
          source: "Makefile a: b"
    """

    [above, below] = String.split(@text, "  # After the tests.\n")
    assert text == above <> added <> "  # After the tests.\n" <> below
    assert YamlText.text_at(text, ["toolchain", "tests", 2]) <> "\n" == String.replace(added, ~r/^    /m, "")
  end

  test "an item in the middle keeps the comments above and in it, and the lines of the fields that did not change" do
    assert {:ok, text} = rewrite(@text, &update_test(&1, 0, fn test -> test |> Map.merge(%{"run" => "mix cover {files}", "dir" => "app", "when" => ["lib/**", "priv/**", "rel/**"]}) end))

    assert text ==
             @text
             |> String.replace("run: mix test {files}", "run: mix cover {files}")
             |> String.replace("- config/**\n", "- priv/**\n        - rel/**\n")
             |> String.replace("source: Makefile\n      # The end of unit.", "source: Makefile\n      dir: app\n      # The end of unit.")

    assert YamlText.text_at(text, ["toolchain", "tests", 0]) =~ "# Fails on a gap.\n  run: mix cover {files}"
  end

  test "a field that is gone, a first field that is gone and a shorter list are taken out of the text" do
    assert {:ok, text} = rewrite(@text, &update_test(&1, 0, fn test -> test |> Map.delete("name") |> Map.put("when", ["lib/**"]) end))
    assert text =~ "    # The unit tests.\n    - test_files: [\"test/**\"]\n"
    assert text =~ "      when: [\"lib/**\"]\n      source"
  end

  test "a mapping takes a new key and a changed one; a quoted key is found" do
    assert {:ok, text} =
             rewrite(
               @text,
               &update_in(&1, ["toolchain", "runtimes"], fn runtimes -> Map.merge(runtimes, %{"node" => "24", "go" => "1.27", "xcodegen" => %{"version" => "2.49.0", "platforms" => ["macos"]}}) end)
             )

    assert text =~ "    # Pinned as CI pins it.\n    node: \"24\"\n    go: \"1.27\"\n    xcodegen:\n      version: \"2.49.0\"\n      platforms: [macos]\n  tests:\n"
    assert YamlText.text_at(text, ["toolchain", "runtimes", "node"]) == ~s(node: "24")
  end

  test "an empty section, a missing one and one written on its key's line get the entry" do
    test = %{"name" => "a", "run" => "x"}
    item = "    - name: a\n      run: x\n"
    assert rewrite("toolchain:\n  tests: []\n  types: []\n", &add_test(&1, test)) == {:ok, "toolchain:\n  tests:\n" <> item <> "  types: []\n"}
    assert rewrite("toolchain:\n  host: linux\n", &add_test(&1, test)) == {:ok, "toolchain:\n  host: linux\n  tests:\n" <> item}
    assert rewrite("version: 7\n", &Map.put(&1, "toolchain", %{"tests" => [test]})) == {:ok, "version: 7\n\ntoolchain:\n  tests:\n" <> item}
    assert rewrite("{}\n# none\n", &Map.put(&1, "a", 1)) == {:error, "its layout is one Symphony does not edit"}
    assert rewrite("# none\ntoolchain: {runtimes: {node: \"22\"}}\n", &put_in(&1, ["toolchain", "runtimes", "go"], "1")) == {:ok, "# none\ntoolchain:\n  runtimes:\n    go: \"1\"\n    node: \"22\"\n"}
  end

  test "items at their key's indentation, one written on one line and one whose dash stands alone are edited too" do
    text = "tests:\n- {name: a, run: x}\n-\n  name: b\n- name: c\n"
    edited = fn document -> update_in(document, ["tests"], fn [a, b, c] -> [Map.put(a, "run", "y"), Map.put(b, "run", "z"), Map.put(c, "run", "w"), "d"] end) end
    assert rewrite(text, edited) == {:ok, "tests:\n- name: a\n  run: y\n- name: b\n  run: z\n- name: c\n  run: w\n- d\n"}
  end

  test "a key in single quotes is found" do
    assert rewrite("runtimes:\n  'go': \"1.26\"\n", &put_in(&1, ["runtimes", "go"], "1.27")) == {:ok, "runtimes:\n  go: \"1.27\"\n"}
  end

  test "a file with Windows line ends, or with none at its end, stays so" do
    text = "a: x\r\ntests:\r\n  - name: a\r\n"
    assert rewrite(text, &update_in(&1, ["tests"], fn tests -> tests ++ [%{"name" => "b"}] end)) == {:ok, text <> "  - name: b\r\n"}
    assert rewrite("a: x\ntests:\n  - name: a", &update_in(&1, ["tests"], fn tests -> tests ++ [%{"name" => "b"}] end)) == {:ok, "a: x\ntests:\n  - name: a\n  - name: b"}
    assert rewrite("a: x\r\nb: y\n", &Map.put(&1, "a", "z")) == {:error, "its lines end in different ways"}
  end

  test "what it cannot change without losing something is refused" do
    assert {:error, why} = rewrite(@text, &put_in(&1, ["toolchain", "host"], "macos"))
    assert why == "the lines to replace hold a comment, or a `#`: host: linux # the default"
    assert {:error, "the lines to replace hold a comment" <> _rest} = rewrite("a:\n  - x\n  # why\n  - y\n", &Map.put(&1, "a", ["x"]))
    # An anchor the rest of the file uses.
    assert {:error, "its layout is one Symphony does not edit"} = rewrite("a: &one [x]\nb: *one\n", &Map.put(&1, "a", ["x", "y"]))
  end
end
