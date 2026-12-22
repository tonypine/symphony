defmodule SymphonyElixir.Infrastructure.VmSetUp do
  @moduledoc """
  What a new host VM is set up with before it is any host's: the part of its making that every VM of its platform
  shares. The machine runs it in the VM, keeps a copy of the VM as it is then, and makes its next VMs from that copy. So it
  holds no enrolment token, no key and nothing that names the machine or the host: those are in the script or
  user-data the VM's identity comes from after it (`SymphonyElixir.Infrastructure.enrolment_user_data/2` and
  `macos_enrolment_script/2`), which writes the address and the authority again.

  It is no more than the download of the host agent, whose `symphony-agent set-up` does the work (Xcode, tools, the desktop
  and no way in over the network on macOS; Docker checked on Linux) and leaves the mark that has the VM pass its checks before
  it takes any work (`SymphonyElixir.Infrastructure.VmCheck`).
  """

  @typedoc "Where a VM downloads the host agent: the agent channel's address, and its authority when it is Symphony's own."
  @type source :: %{
          required(:agent_url) => String.t(),
          optional(:ca_pem) => String.t() | nil,
          optional(atom()) => term()
        }

  @folder "/etc/symphony-agent"

  @doc "The script (`macos`) or cloud-init user-data (any other) that sets a new VM up."
  @spec script(String.t() | nil, source()) :: String.t()
  def script("macos", %{agent_url: agent_url} = source) do
    ca_pem = source[:ca_pem]
    authority = if ca_pem, do: ["cat > #{@folder}/ca.pem <<'PEM'", String.trim_trailing(ca_pem), "PEM"], else: []

    lines =
      [
        "#!/bin/sh",
        "# What every Symphony host VM on a Mac has: nothing here is of one host.",
        "set -eu",
        "umask 022",
        "mkdir -p #{@folder} /opt/symphony",
        "printf '%s' #{shell_quote(agent_url)} > #{@folder}/url"
      ] ++
        authority ++
        [
          download(ca_pem, "/opt/symphony/symphony-agent.new", "darwin-arm64"),
          "chmod 0755 /opt/symphony/symphony-agent.new",
          "mv -f /opt/symphony/symphony-agent.new /opt/symphony/symphony-agent",
          "/opt/symphony/symphony-agent set-up"
        ]

    Enum.join(lines, "\n") <> "\n"
  end

  # The VM turns itself off once the script ended, however it did, which is how the machine knows: what failed is then
  # on the seed disk, which the machine reads (`setUpSaid` in the agent's `internal/hyperv`).
  def script(_linux, %{agent_url: agent_url} = source) do
    ca_pem = source[:ca_pem]
    files = [{"#{@folder}/url", agent_url}] ++ if(ca_pem, do: [{"#{@folder}/ca.pem", ca_pem}], else: [])

    files = files ++ [{"#{@folder}/set-up.sh", linux_script(ca_pem)}]

    Enum.join(
      [
        "#cloud-config",
        "write_files:",
        Enum.map_join(files, "\n", fn {path, content} -> "  - path: #{path}\n    permissions: \"0644\"\n    content: #{Jason.encode!(content)}" end),
        "runcmd:",
        "  - [sh, #{@folder}/set-up.sh]",
        "power_state:",
        "  mode: poweroff"
      ],
      "\n"
    ) <> "\n"
  end

  # `symphony-agent set-up` names the step that fails itself; a download that fails is told here.
  defp linux_script(ca_pem) do
    """
    #!/bin/sh
    # What every Symphony host VM on Linux has: nothing here is of one host.
    umask 022
    said=$(
      exec 2>&1
      set -e
      echo "downloading the host agent"
      #{download(ca_pem, "/usr/local/bin/symphony-agent", "$(dpkg --print-architecture)")}
      chmod 0755 /usr/local/bin/symphony-agent
      /usr/local/bin/symphony-agent set-up
    )
    ended=$?
    printf '%s\\n' "$said"
    [ "$ended" -eq 0 ] && said=done
    seed=$(mktemp -d)
    mount -L CIDATA "$seed"
    printf '%s' "$said" | tail -c 2000 > "$seed/set-up.txt"
    umount "$seed"
    """
  end

  @doc "The command that downloads the host agent for `arch` to `path`, trusting Symphony's own authority when there is one."
  @spec download(String.t() | nil, String.t(), String.t()) :: String.t()
  def download(ca_pem, path, arch) do
    authority = if ca_pem, do: " --cacert #{@folder}/ca.pem", else: ""
    "curl -fsSL --retry 30 --retry-all-errors --retry-delay 5#{authority} -o #{path} \"$(cat #{@folder}/url)/binary/#{arch}\""
  end

  @doc "A text in single quotes for sh: a quote inside closes, escapes and reopens."
  @spec shell_quote(String.t()) :: String.t()
  def shell_quote(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"
end
