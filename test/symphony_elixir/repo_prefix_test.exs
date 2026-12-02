defmodule SymphonyElixir.RepoPrefixTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.SystemSchema
  alias SymphonyElixir.RepoPrefix

  defp symphony(repos, issues \\ %{"provider" => "memory"}) do
    %{
      "issues" => issues,
      "execution" => %{"harnesses" => %{"claude" => %{"command" => "claude", "small_model" => %{"anthropic" => "small-test"}}}},
      "runs" => %{"default" => %{"harness" => "claude", "provider" => "anthropic", "model" => "claude-test"}},
      "repositories" => Enum.map(repos, &Map.put_new(&1, "workflow", "WORKFLOW.md"))
    }
  end

  defp parse(repos, issues \\ %{"provider" => "memory"}), do: SystemSchema.parse(symphony(repos, issues))

  describe "the setting in symphony.yml" do
    test "is read through the config schema, uppercase, and is the repo's effective prefix" do
      assert {:ok, system} =
               parse([
                 %{"key" => "symphony", "prefix" => " sy ", "route" => %{"projects" => ["Symphony"]}},
                 %{"key" => "app", "route" => %{"team" => "ENG"}}
               ])

      assert [%{name: "symphony", prefix: "SY"}, %{name: "app", prefix: nil}] = system.repos
      assert RepoPrefix.effective(system.repos, SystemSchema.static_team_keys(system)) == %{"symphony" => "SY", "app" => "AP"}
      assert "repositories[].prefix" in SystemSchema.operator_key_paths()
    end

    test "a prefix equal to the repo's Linear team key is refused, naming the prefix and the team key" do
      assert {:error, {:invalid_symphony_config, message}} = parse([%{"key" => "app", "prefix" => "eng", "route" => %{"team" => "ENG"}}])
      assert message =~ "`repositories[app].prefix` ENG is the key of its Linear team ENG"

      # The `issues` team is the repo's team when its route names none.
      assert {:error, {:invalid_symphony_config, message}} =
               parse([%{"key" => "app", "prefix" => "TP"}], %{"provider" => "memory", "linear" => %{"scope" => %{"team" => "TP"}}})

      assert message =~ "`repositories[app].prefix` TP is the key of its Linear team TP"
    end

    test "two repos with the same prefix are refused, naming both repos" do
      assert {:error, {:invalid_symphony_config, message}} =
               parse([
                 %{"key" => "app", "prefix" => "AB", "route" => %{"team" => "ENG"}},
                 %{"key" => "web", "prefix" => "ab", "route" => %{"team" => "WEB"}}
               ])

      assert message =~ "`repositories[app].prefix` AB is also the prefix of web: repos app and web cannot share a prefix"
      assert message =~ "`repositories[web].prefix` AB is also the prefix of app"
    end

    test "a prefix that is not 2 to 6 letters or digits starting with a letter is refused" do
      for bad <- ["S", "1SY", "SY-1", "SYMPHONY", 12] do
        assert {:error, {:invalid_symphony_config, message}} = parse([%{"key" => "app", "prefix" => bad}])
        assert message =~ "must be 2 to 6 letters or digits, starting with a letter", inspect(bad)
      end
    end
  end

  test "the symphony repo's prefix in the repository's symphony.yml is SY" do
    {:ok, config} = YamlElixir.read_from_file("symphony.yml")
    assert {:ok, system} = SystemSchema.parse(config)
    assert %{prefix: "SY"} = Enum.find(system.repos, &(&1.name == "symphony"))
  end

  test "the Director's repo-prefix QA fixture loads: one repo with SY, one with its default prefix" do
    fixture = "macos/Tests/Fixtures/director-app/repo-prefix"
    {:ok, config} = YamlElixir.read_from_file(Path.join(fixture, "config/symphony.yml"))
    assert {:ok, system} = SystemSchema.parse(config)
    prefixes = RepoPrefix.effective(system.repos, %{"symphony" => ["TP"], "web-shop" => ["WEB"]})

    repos = fixture |> Path.join("api/v1/repos.json") |> File.read!() |> Jason.decode!() |> Map.fetch!("repos")
    assert for(repo <- repos, into: %{}, do: {repo["key"], repo["effective_prefix"]}) == prefixes
    assert prefixes == %{"symphony" => "SY", "web-shop" => "WE"}
  end

  describe "the default rule" do
    test "a repo with no prefix takes the first two letters of its key, lengthened until it is free" do
      repos = [%{name: "symphony"}, %{name: "sync"}, %{name: "syntax"}, %{name: "my-app"}]
      assert RepoPrefix.effective(repos) == %{"symphony" => "SY", "sync" => "SYN", "syntax" => "SYNT", "my-app" => "MY"}
    end

    test "a default is never a set prefix, another repo's default or any repo's Linear team key" do
      repos = [%{name: "symphony", prefix: "TPX"}, %{name: "tpx"}, %{name: "web", prefix: "WE"}, %{name: "weather"}]
      prefixes = RepoPrefix.effective(repos, %{"web" => ["WEA"], "symphony" => ["tp"]})

      assert prefixes == %{"symphony" => "TPX", "tpx" => "TP2", "web" => "WE", "weather" => "WEAT"}
      assert prefixes |> Map.values() |> Enum.uniq() |> length() == 4
    end

    test "a short key or one starting with digits still gets a prefix of the right form" do
      prefixes = RepoPrefix.effective([%{name: "x"}, %{name: "42"}, %{name: "9lives"}])
      assert prefixes == %{"x" => "XR", "42" => "RE", "9lives" => "LI"}
      assert Enum.all?(Map.values(prefixes), &RepoPrefix.valid_form?/1)
    end

    test "numbering follows the two-letter stem once every lengthening is taken" do
      taken = for prefix <- ["AB", "AB2"], do: %{name: "set-#{prefix}", prefix: prefix}
      assert %{"ab" => "AB3"} = RepoPrefix.effective(taken ++ [%{name: "ab"}])
    end
  end

  describe "refusals" do
    test "name the repo, the prefix and the reason, and an unset prefix is never refused" do
      repos = [%{name: "symphony", prefix: "TP"}, %{name: "app", prefix: nil}]

      assert [reason] = RepoPrefix.refusals(repos, %{"symphony" => ["TP"], "app" => ["AP"]})
      assert reason =~ "`repositories[symphony].prefix` TP is the key of its Linear team TP"
      assert RepoPrefix.refusal("app", nil, repos, %{"app" => ["AP"]}) == nil
      assert RepoPrefix.refusal("app", "ap", repos, %{"app" => ["AP"]}) =~ "`repositories[app].prefix` AP is the key of its Linear team AP"
      assert RepoPrefix.normalize(nil) == nil
      assert RepoPrefix.normalize("  ") == nil
    end

    test "without team keys, only a prefix two repos share is refused" do
      repos = [%{name: "symphony", prefix: "SY"}, %{name: "app", prefix: "TP"}]

      assert RepoPrefix.refusals(repos) == []
      assert RepoPrefix.refusal("app", "TP", repos) == nil
      assert RepoPrefix.refusal("app", "sy", repos) =~ "app"
    end
  end
end
