defmodule SymphonyElixir.Infrastructure.ComposeTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.Compose

  test "postgres and redis render into one project of the environment, reading their passwords from files" do
    project = Compose.project("Mayor_Profile", "Staging", %{"postgres" => %{}, redis: %{}, site: %{}})

    assert %{name: "mayor_profile-staging", services: ["postgres", "redis"], images: ["postgres:17-alpine", "redis:7-alpine"]} = project

    assert project.secrets == [
             %{name: "Mayor_Profile/Staging/POSTGRES_PASSWORD", file: "secrets/postgres_password"},
             %{name: "Mayor_Profile/Staging/REDIS_PASSWORD", file: "secrets/redis_password"}
           ]

    compose = Jason.decode!(project.files["compose.yml"])
    assert compose["name"] == "mayor_profile-staging"
    assert compose["secrets"] == %{"postgres_password" => %{"file" => "./secrets/postgres_password"}, "redis_password" => %{"file" => "./secrets/redis_password"}}
    assert compose["volumes"] == %{"postgres_data" => %{}, "redis_data" => %{}}

    postgres = compose["services"]["postgres"]
    assert postgres["environment"]["POSTGRES_PASSWORD_FILE"] == "/run/secrets/postgres_password"
    assert postgres["volumes"] == ["postgres_data:/var/lib/postgresql/data"]
    assert ["CMD-SHELL", "pg_isready" <> _rest] = postgres["healthcheck"]["test"]

    redis = compose["services"]["redis"]
    assert ["sh", "-c", command] = redis["command"]
    assert command =~ ~S{--requirepass "$$(cat /run/secrets/redis_password)"}
    assert redis["volumes"] == ["redis_data:/data"]
  end

  test "an environment with no service the renderer knows has no project" do
    assert Compose.project("cycle", "dev", %{"site" => %{}, "api" => %{}}) == nil
    assert Compose.project("cycle", "dev", %{}) == nil
    assert Compose.rendered_services() == ["postgres", "redis"]
  end

  test "a project name keeps only what Compose accepts" do
    assert Compose.project_name("my.repo", "pr 12/x") == "my-repo-pr-12-x"
  end
end
