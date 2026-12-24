defmodule SymphonyElixir.Runner.PackageCache do
  @moduledoc """
  The package cache of the run's host, for the manifest's `install` commands (`SymphonyElixir.Runner.Prepare`).

  The host agent keeps the packages its sandboxes install and serves them at its egress proxy
  (`host_agent/internal/packagecache`). The sandbox names its address in `SYMPHONY_PACKAGE_CACHE`. An install command
  gets it as the registry its package managers read from (`NPM_CONFIG_REGISTRY`, and `pnpm_config_registry`, which pnpm
  reads from version 11 on; `HEX_MIRROR_URL`, which Hex reads and Mix does not: Mix would look for Hex itself at
  `HEX_MIRROR`). No other command gets it, the agent's shell neither.

  A registry goes to the command only when the cache answers for it (`source_address/1`) and the repository installs from
  the public one:

    * npm's when the repository has a `package.json`, and no configuration of its own names a default registry or a
      credential for npm's: those are the repository's to keep, and a private package is never asked of the cache;
    * Hex's when it has a `mix.exs`, and no `mix.lock` names a private organization's package.

  The cache never makes an install fail, and never changes a lockfile: when the command fails with it, or leaves a
  lockfile changed (pnpm writes other addresses in it than without the cache), the lockfiles are put back as they were
  and the command runs again without it. That second answer is the command's.
  """

  alias SymphonyElixir.Runner.Git
  alias SymphonyElixir.StepList.Inputs

  require Logger

  @address_variable "SYMPHONY_PACKAGE_CACHE"
  @answer_timeout_ms 2_000

  @npm_configuration_files ~w(.npmrc .yarnrc bunfig.toml pnpm-workspace.yaml)
  # `registry=`, pnpm's `registries:`, yarn's `registry "..."`; not a scope's (`@acme:registry=`).
  @own_npm_registry ~r/^\s*"?registr(y|ies)"?[\s:=]|^\s*_auth|^\s*"?\/\/registry\.npmjs\.org\/?:_/m
  @private_hex_package ~s("hexpm:)

  @typedoc "Runs the command, with the text to put before it (`\"\"` for none)."
  @type run_with_prefix :: (String.t() -> SymphonyElixir.Runner.Runtimes.command_result())

  @doc """
  The address in the host's package cache of one of its sources (`"npm"`, `"hex"`, `"playwright"`), with no slash at its
  end; nil when the sandbox names no cache, or the cache does not answer for that source, as when the run may not reach it.
  """
  @spec source_address(String.t()) :: String.t() | nil
  def source_address(source) do
    with cache when cache not in [nil, ""] <- System.get_env(@address_variable),
         address = "#{cache}/#{source}",
         {:ok, %Req.Response{status: 200}} <- Req.head(address <> "/", retry: false, receive_timeout: @answer_timeout_ms, connect_options: [timeout: @answer_timeout_ms]) do
      address
    else
      _no_cache -> nil
    end
  end

  @doc "Runs an install command in `workspace` with the cache's registries, and again without them when it has to (see the moduledoc)."
  @spec run_install(Path.t(), run_with_prefix()) :: SymphonyElixir.Runner.Runtimes.command_result()
  def run_install(workspace, run) do
    case registry_variables(workspace) do
      [] -> run.("")
      variables -> run_with_cache(workspace, run, "export #{Enum.join(variables, " ")}; ")
    end
  end

  defp run_with_cache(workspace, run, prefix) do
    lockfiles = lockfiles(workspace)

    case run.(prefix) do
      {:ok, {_output, 0}} = installed ->
        if lockfiles(workspace) == lockfiles, do: installed, else: run_without_cache(workspace, run, lockfiles, "changed a lockfile")

      {:ok, {_output, status}} ->
        run_without_cache(workspace, run, lockfiles, "failed (exit #{status})")

      not_run_to_its_end ->
        not_run_to_its_end
    end
  end

  defp run_without_cache(workspace, run, lockfiles, why) do
    Logger.info("An install command #{why} with the host's package cache: it runs again without it")
    put_back(workspace, lockfiles)
    run.("")
  end

  defp registry_variables(workspace) do
    if System.get_env(@address_variable) in [nil, ""] do
      []
    else
      files = files(workspace)
      npm_variables(workspace, files) ++ hex_variables(workspace, files)
    end
  end

  defp npm_variables(workspace, files) do
    # The repository's root one is read even when git ignores it, and the home folder's applies to every install.
    home = System.get_env("HOME") || System.user_home!()
    configuration = [Path.join(workspace, ".npmrc"), Path.join(home, ".npmrc") | named(workspace, files, @npm_configuration_files)]

    with true <- named(workspace, files, ["package.json"]) != [],
         false <- Enum.any?(configuration, &(read(&1) =~ @own_npm_registry)),
         address when is_binary(address) <- source_address("npm") do
      ["NPM_CONFIG_REGISTRY='#{address}/'", "pnpm_config_registry='#{address}/'"]
    else
      _not_the_public_registry -> []
    end
  end

  defp hex_variables(workspace, files) do
    with true <- named(workspace, files, ["mix.exs"]) != [],
         false <- Enum.any?(named(workspace, files, ["mix.lock"]), &(read(&1) =~ @private_hex_package)),
         address when is_binary(address) <- source_address("hex") do
      ["HEX_MIRROR_URL='#{address}'"]
    else
      _not_the_public_registry -> []
    end
  end

  # The files of the repository, those git does not hold yet among them; none of what it ignores.
  defp files(workspace) do
    case Git.run(["ls-files", "--cached", "--others", "--exclude-standard", "-z"], workspace, nil) do
      {:ok, listed} -> String.split(listed, <<0>>, trim: true)
      {:error, _not_a_clone} -> []
    end
  end

  defp named(workspace, files, names), do: for(file <- files, Path.basename(file) in names, do: Path.join(workspace, file))

  defp read(path) do
    case File.read(path) do
      {:ok, content} -> content
      {:error, _none} -> ""
    end
  end

  # Each lockfile's content, by its path; one that git holds and the workspace does not is left out.
  defp lockfiles(workspace) do
    for path <- named(workspace, files(workspace), Inputs.lockfile_names()), {:ok, content} <- [File.read(path)], into: %{}, do: {path, content}
  end

  defp put_back(workspace, lockfiles) do
    workspace |> lockfiles() |> Map.keys() |> Enum.reject(&is_map_key(lockfiles, &1)) |> Enum.each(&File.rm!/1)
    Enum.each(lockfiles, fn {path, content} -> File.write!(path, content) end)
  end
end
