defmodule SymphonyElixir.StaticChecks.OtherAdaptersTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.StaticChecks.{Adapter, GoModule, Gradle, SwiftPackage}

  setup do
    dir = Path.join(System.tmp_dir!(), "static-adapters-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir, setup: %{workspace: dir, project_dir: dir}}
  end

  defp write!(dir, path, text \\ "") do
    File.mkdir_p!(Path.dirname(Path.join(dir, path)))
    File.write!(Path.join(dir, path), text)
  end

  describe "a Go module" do
    test "formats its changed Go files and vets their packages", ctx do
      write!(ctx.dir, "go.mod")
      assert GoModule.name() == "Go module"
      assert GoModule.project?(ctx.dir)

      files = ["main.go", "pkg/store/store.go", "pkg/store/store_test.go", "README.md"]

      assert [%{name: "gofmt", command: command, check: check, check_lists: true, parse: listed}] = GoModule.fixers(files, ctx.setup)
      assert command == ["gofmt", "-w", "main.go", "pkg/store/store.go", "pkg/store/store_test.go"]
      assert check == ["gofmt", "-l", "main.go", "pkg/store/store.go", "pkg/store/store_test.go"]
      assert listed.("main.go\npkg/store/store.go\n") == [%{file: "main.go", line: nil, message: "not formatted"}, %{file: "pkg/store/store.go", line: nil, message: "not formatted"}]

      assert [%{name: "go vet", command: ["go", "vet", ".", "./pkg/store"], parse: vet}] = GoModule.checks(files, ctx.setup)

      assert vet.("# example.com/app/pkg/store\n./pkg/store/store.go:12:2: unreachable code\nmain.go:3: missing return\n") == [
               %{file: "pkg/store/store.go", line: 12, message: "unreachable code"},
               %{file: "main.go", line: 3, message: "missing return"}
             ]

      assert GoModule.fixers(["README.md"], ctx.setup) == []
      assert GoModule.checks(["README.md"], ctx.setup) == []
    end
  end

  describe "a Gradle build" do
    setup ctx do
      write!(ctx.dir, "gradlew")
      write!(ctx.dir, "settings.gradle.kts")
      write!(ctx.dir, "build.gradle.kts", "plugins { kotlin(\"jvm\") }")
      write!(ctx.dir, "core/model/build.gradle.kts", "plugins { id(\"cycle.library\") }")
      :ok
    end

    test "has nothing to run until a build file names ktlint", ctx do
      assert Gradle.name() == "Gradle"
      assert Gradle.project?(ctx.dir)

      files = ["core/model/src/main/kotlin/Shift.kt"]
      assert Gradle.fixers(files, ctx.setup) == []
      assert Gradle.checks(files, ctx.setup) == []

      write!(ctx.dir, "gradle/libs.versions.toml", "ktlint = \"12.1.0\"")

      assert [%{name: "ktlintFormat", command: ["./gradlew", "ktlintFormat"]} = fixer] = Gradle.fixers(files, ctx.setup)
      refute Map.has_key?(fixer, :check)
      assert [%{name: "ktlintCheck", command: ["./gradlew", "ktlintCheck"], parse: parse}] = Gradle.checks(files, ctx.setup)

      assert parse.("> Task :core:model:ktlintMainSourceSetCheck FAILED\n/work/core/model/src/main/kotlin/Shift.kt:3:1 Unused import (no-unused-imports)\nbuild.gradle.kts:9:5: Missing newline\n") == [
               %{file: "/work/core/model/src/main/kotlin/Shift.kt", line: 3, message: "Unused import (no-unused-imports)"},
               %{file: "build.gradle.kts", line: 9, message: "Missing newline"}
             ]

      # Only a Kotlin change runs it.
      assert Gradle.fixers(["README.md"], ctx.setup) == []
      assert Gradle.checks(["core/model/src/main/java/Shift.java"], ctx.setup) == []
    end

    test "the build file of a changed file's module may name it", ctx do
      write!(ctx.dir, "core/model/build.gradle.kts", "plugins { id(\"org.jlleitschuh.gradle.ktlint\") }")

      assert [%{name: "ktlintCheck"}] = Gradle.checks(["core/model/src/main/kotlin/Shift.kt"], ctx.setup)
      assert Gradle.checks(["app/src/main/kotlin/Main.kt"], ctx.setup) == []
    end
  end

  describe "a Swift package" do
    test "formats and lints its changed Swift files only with the tools it has a configuration for", ctx do
      write!(ctx.dir, "Package.swift")
      assert SwiftPackage.name() == "Swift package"
      assert SwiftPackage.project?(ctx.dir)

      files = ["Sources/Core/Shift.swift", "Tests/CoreTests/ShiftTests.swift", "README.md"]
      assert SwiftPackage.fixers(files, ctx.setup) == []
      assert SwiftPackage.checks(files, ctx.setup) == []

      write!(ctx.dir, ".swiftformat")
      write!(ctx.dir, ".swiftlint.yml")

      assert [%{name: "swiftformat", command: command, check: check, parse: parse}] = SwiftPackage.fixers(files, ctx.setup)
      assert command == ["swiftformat", "Sources/Core/Shift.swift", "Tests/CoreTests/ShiftTests.swift"]
      assert check == ["swiftformat", "--lint", "Sources/Core/Shift.swift", "Tests/CoreTests/ShiftTests.swift"]

      assert parse.("Running SwiftFormat...\n/work/Sources/Core/Shift.swift:3:1: warning: (indent) Indent code in accordance with the scope level.\n") ==
               [%{file: "/work/Sources/Core/Shift.swift", line: 3, message: "(indent) Indent code in accordance with the scope level."}]

      assert [%{name: "swiftlint", command: ["swiftlint", "lint", "--quiet", "Sources/Core/Shift.swift", "Tests/CoreTests/ShiftTests.swift"]}] = SwiftPackage.checks(files, ctx.setup)

      assert SwiftPackage.fixers(["README.md"], ctx.setup) == []
      assert SwiftPackage.checks(["README.md"], ctx.setup) == []
    end
  end

  test "the shared readers take a file, a line and a message, or a file alone" do
    assert Adapter.located("a.go:3: one\nnoise\n", ~r/^(\S+):(\d+): (.+)$/) == [%{file: "a.go", line: 3, message: "one"}]
    assert Adapter.unformatted("a.go\r\nnot a file\n", ~r/^(\S+\.go)$/) == [%{file: "a.go", line: nil, message: "not formatted"}]
    assert Adapter.with_extension(["a.go", "b.md"], [".go"]) == ["a.go"]
  end
end
