defmodule SymphonyElixir.Infrastructure.SecretsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.Secrets.{Keychain, MemoryKey, Store}

  @key :binary.copy(<<7>>, 32)

  setup do
    dir = Path.join(System.tmp_dir!(), "infrastructure-secrets-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    %{path: Path.join([dir, "Application Support", "symphony", "infrastructure", "secrets.enc"])}
  end

  defp start_store!(opts) do
    name = :"secrets_#{System.unique_integer([:positive])}"
    {:ok, pid} = start_supervised({Store, Keyword.merge([name: name, key_source: MemoryKey, key_source_opts: [key: @key]], opts)}, id: name)
    pid
  end

  describe "the store" do
    test "keeps every kind of value in one encrypted file, never in clear", %{path: file} do
      store = start_store!(file: file)

      assert {:error, :not_found} = Store.fetch("sec_1", store)
      assert :ok = Store.put("sec_1", %{"api_key" => "mgc-key-7f3a9c"}, store)
      assert :ok = Store.put("sec_2", "postgres://u:p4ss@db", store)
      assert :ok = Store.put("sec_2", "postgres://u:n3w@db", store)

      assert {:ok, %{"api_key" => "mgc-key-7f3a9c"}} = Store.fetch("sec_1", store)
      assert {:ok, "postgres://u:n3w@db"} = Store.fetch("sec_2", store)

      contents = File.read!(file)
      assert "SYMSEC1" <> _rest = contents
      refute contents =~ "mgc-key-7f3a9c"
      refute contents =~ "p4ss"
      assert %{mode: mode} = File.stat!(file)
      assert Bitwise.band(mode, 0o777) == 0o600

      assert :ok = Store.delete("sec_1", store)
      assert :ok = Store.delete("sec_1", store)
      assert {:error, :not_found} = Store.fetch("sec_1", store)

      # Another process with the same key reads the same file: it is the store, not memory.
      again = start_store!(file: file)
      assert {:ok, "postgres://u:n3w@db"} = Store.fetch("sec_2", again)
    end

    test "a file under another key, or not a store, is unreadable", %{path: file} do
      store = start_store!(file: file)
      :ok = Store.put("sec_1", "value", store)

      other = start_store!(file: file, key_source_opts: [key: :binary.copy(<<9>>, 32)])
      assert {:error, {:secret_store_unreadable, :decrypt_failed}} = Store.fetch("sec_1", other)
      assert {:error, {:secret_store_unreadable, :decrypt_failed}} = Store.put("sec_2", "value", other)

      File.write!(file, "plain text")
      assert {:error, {:secret_store_unreadable, :not_a_store}} = Store.fetch("sec_1", store)

      File.rm!(file)
      File.mkdir_p!(file)
      assert {:error, {:secret_store_unreadable, :eisdir}} = Store.fetch("sec_1", store)
    end

    test "a key source that fails leaves the store unavailable, and the key never shows in its status", %{path: file} do
      store = start_store!(file: file, key_source_opts: [key: "short"])
      assert {:error, {:secret_store_unavailable, :invalid_key}} = Store.fetch("sec_1", store)
      assert {:error, {:secret_store_unavailable, :invalid_key}} = Store.put("sec_1", "v", store)
      refute File.exists?(file)
      assert inspect(:sys.get_status(store)) =~ "invalid_key"

      ready = start_store!(file: file)
      status = inspect(:sys.get_status(ready), limit: :infinity)
      assert status =~ ":redacted"
      refute status =~ inspect(@key)
    end

    test "a key source that raises, or answers no key, leaves the store unavailable, not the engine down", %{path: file} do
      raising = start_store!(file: file, key_source: __MODULE__.RaisingKey)
      assert {:error, {:secret_store_unavailable, {:key_source_crashed, ErlangError}}} = Store.fetch("sec_1", raising)

      exiting = start_store!(file: file, key_source: __MODULE__.ExitingKey)
      assert {:error, {:secret_store_unavailable, {:key_source_crashed, :exit}}} = Store.put("sec_1", "v", exiting)

      short = start_store!(file: file, key_source: __MODULE__.ShortKey)
      assert {:error, {:secret_store_unavailable, :invalid_key}} = Store.fetch("sec_1", short)
      refute File.exists?(file)

      # The Keychain source itself, with no `security` command to run, is one that raises.
      missing = fn _command, _args, _input -> System.cmd("symphony-no-such-command", []) end
      keychain = start_store!(file: file, key_source: Keychain, key_source_opts: [runner: missing])
      assert {:error, {:secret_store_unavailable, {:key_source_crashed, ErlangError}}} = Store.fetch("sec_1", keychain)
    end

    test "with no options, the store starts under its own name, the one the app runs" do
      assert {:error, {:already_started, pid}} = Store.start_link()
      assert pid == Process.whereis(Store)
    end

    test "a store that is not running says so" do
      assert {:error, :secret_store_not_started} = Store.fetch("sec_1", :no_such_store)
    end

    test "with no file configured, the file is under the state root, in Application Support in the app" do
      assert Store.default_file() == Path.join([SymphonyElixir.Paths.state_root(), "infrastructure", "secrets.enc"])
    end
  end

  describe "the key sources" do
    test "memory gives the key it is given, else one key per VM" do
      assert {:ok, @key} = MemoryKey.fetch_key(key: @key)

      # The app's store already read the VM's key at boot: put it back once this test made its own.
      vm_key = :persistent_term.get({MemoryKey, :key}, nil)
      :persistent_term.erase({MemoryKey, :key})
      on_exit(fn -> if vm_key, do: :persistent_term.put({MemoryKey, :key}, vm_key) end)

      assert {:ok, <<_::256>> = key} = MemoryKey.fetch_key([])
      assert {:ok, ^key} = MemoryKey.fetch_key([])
      assert {:error, :invalid_key} = MemoryKey.fetch_key(key: "short")
    end

    test "the Keychain reads the key it holds" do
      runner = fn "security", ["find-generic-password", "-s", "Symphony infrastructure secrets", "-a", "symphony", "-w"], nil -> {Base.encode16(@key) <> "\n", 0} end
      assert {:ok, @key} = Keychain.fetch_key(runner: runner)
    end

    test "the Keychain holding no key gets a new one, kept there through standard input, never in a command's arguments" do
      test = self()

      runner = fn command, args, input ->
        send(test, {:ran, command, args, input})

        case args do
          ["find-generic-password" | _args] -> {"security: SecKeychainSearchCopyNext: The specified item could not be found in the keychain.", 44}
          ["-i"] -> {"", 0}
        end
      end

      assert {:ok, <<_::256>> = key} = Keychain.fetch_key(runner: runner, service: ~s(test "service"))
      ran = ran_commands([])

      assert [
               {"security", ["find-generic-password", "-s", ~s(test "service"), "-a", "symphony", "-w"], nil},
               {"security", ["-i"], input}
             ] = ran

      assert input == ~s(add-generic-password -s "test service" -a symphony -w ) <> Base.encode16(key, case: :lower)

      # The key, raw or encoded, is in no command or argument of any command run.
      forms = [key, Base.encode16(key), Base.encode16(key, case: :lower), Base.encode64(key)]

      for {command, args, _input} <- ran, word <- [command | args], form <- forms do
        refute String.contains?(word, form)
      end
    end

    test "a command run with input gets it on its standard input, and one that hangs times out" do
      assert {"one line\n", 0} = Keychain.run("cat", [], "one line")
      assert {"7\n", 3} = Keychain.run("sh", ["-c", "wc -c | tr -d ' '; exit 3"], "secret")
      assert {"", :timeout} = Keychain.run("sleep", ["1"], "x", 50)
      assert {"plain\n", 0} = Keychain.run("echo", ["plain"], nil)
    end

    test "a Keychain that fails names the step and status, never the output" do
      read_failed = fn "security", _args, nil -> {"the key is abc", 51} end
      assert {:error, {:keychain_read_failed, 51}} = Keychain.fetch_key(runner: read_failed)

      write_failed = fn
        "security", ["find-generic-password" | _args], nil -> {"", 44}
        "security", ["-i"], _input -> {"denied", 1}
      end

      assert {:error, {:keychain_write_failed, 1}} = Keychain.fetch_key(runner: write_failed)

      not_a_key = fn "security", _args, nil -> {"not hex", 0} end
      assert {:error, :keychain_key_invalid} = Keychain.fetch_key(runner: not_a_key)
    end
  end

  defp ran_commands(acc) do
    receive do
      {:ran, command, args, input} -> ran_commands([{command, args, input} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defmodule RaisingKey do
    @moduledoc false
    def fetch_key(_opts), do: raise(ErlangError, original: :enoent)
  end

  defmodule ExitingKey do
    @moduledoc false
    def fetch_key(_opts), do: exit(:no_keychain)
  end

  defmodule ShortKey do
    @moduledoc false
    def fetch_key(_opts), do: {:ok, "short"}
  end
end
