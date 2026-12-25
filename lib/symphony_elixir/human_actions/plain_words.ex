defmodule SymphonyElixir.HumanActions.PlainWords do
  @moduledoc """
  Finds code in a decision request, which the Director reads in plain words
  (`docs/standards/decision-writing.md`).

  `linear_request_human_action` refuses a request whose words hold any of these tokens:

  - backticks;
  - template syntax: `{%` or `%}`;
  - a path (`lib/…`, `./setup`, a link) or a file name with an extension (`foo.ex`, `*.liquid`,
    `.md`);
  - a commit hash: a run of 7 to 40 hex characters with both a digit and a letter;
  - a branch name: `auto/…` or `origin/…`;
  - Symphony's internal words, which mean nothing to the Director: `head`, `verdict`, `hold` and
    `feed` (and their plurals).

  One kind of path is a place for the Director to look rather than code: a file in a ticket's
  workspace, such as the HTML prototype a design review asks them to open in a browser. In `why`,
  `decision.question` and each option's `effect`, an absolute path under the configured workspace
  root, or a `file://` link to one, passes (`findings/2`'s `:workspace_root`), and the Director's app
  shows it as a link. An absolute path or `file://` link outside the root is refused as
  `:outside_workspace`, and the message names the root. Every other field, and a relative path or
  any other link anywhere, is refused as before.

  Ticket identifiers (`TP-891`), PR numbers (`#448`, `PR #448`), numbers, a slash alone between words
  (`publish / release`) and ordinary sentences pass. Symphony's own requests are written to pass the same check: their fixed words are plain, and
  the text they quote from elsewhere (a ticket's title, a failure's reason) goes through `scrub/1`,
  which says each token of code in plain words, before it is quoted.
  """

  @typedoc "What kind of code a token is."
  @type kind :: :backticks | :template | :branch | :link | :path | :file | :hash | :jargon | :outside_workspace

  @typedoc "One token of code found in a field of a request."
  @type finding :: %{field: String.t(), token: String.t(), kind: kind()}

  @backtick_span ~r/`[^`\n]*`|`/
  @template_span ~r/\{%.*?%\}|\{%|%\}/
  # The fields a file location for the Director to open may sit in.
  @location_field ~r/^(?:why|decision\.question|decision\.options\[\d+\]\.effect)$/
  @branch ~r/^(?:auto|origin)\/\S+$/
  @link ~r/^[a-z][a-z0-9+.-]*:\/\/\S+$/i
  @file_name ~r/^(?<stem>[\w*.-]*)\.[A-Za-z][A-Za-z0-9]{0,9}$/
  @hash ~r/^(?=[0-9a-f]*[0-9])(?=[0-9a-f]*[a-f])[0-9a-f]{7,40}$/i
  # Each internal word with the plain words `scrub/1` says it in.
  @jargon %{
    "head" => "latest change",
    "heads" => "latest changes",
    "verdict" => "result",
    "verdicts" => "results",
    "hold" => "pause",
    "holds" => "pauses",
    "feed" => "list",
    "feeds" => "lists"
  }
  @stand_ins %{branch: "a branch", link: "a link", path: "a file", file: "a file", hash: "a commit"}
  @path_roots ~w(lib test priv docs config macos src bin scripts deps tmp .github .symphony .agents .claude Sources Tests)
  @leading ~r/^[(\[{<"'“‘]+/u
  @trailing ~r/[)\]}>"'”’,;:!?….]+$/u

  @labels %{
    backticks: "backticks",
    template: "template syntax",
    branch: "the branch name",
    link: "the link",
    path: "the path",
    file: "the file name",
    hash: "the commit hash",
    jargon: "the internal word",
    outside_workspace: "the file location outside the workspace root"
  }

  @doc """
  The code in `request`'s words: its title, question, why, what waits if unanswered, what it
  unblocks, the recommendation's reason, and each option's label, effect and trade-offs. The request
  is the map `SymphonyElixir.HumanActions.Request.render_hold/2` renders; each finding names the
  field as the tool's input names it (`decision.options[0].effect`).

  `opts[:workspace_root]` is the configured workspace root: an absolute path or `file://` link
  under it in `why`, `decision.question` or an option's `effect` is no finding, and one outside it
  is `:outside_workspace`. Without a root every path is a finding, as in any other field.
  """
  @spec findings(map(), keyword()) :: [finding()]
  def findings(request, opts \\ []) do
    root = opts |> Keyword.get(:workspace_root) |> expand_root()

    request
    |> fields()
    |> Enum.flat_map(fn {field, text} ->
      location_field? = Regex.match?(@location_field, field)

      for {kind, token} <- tokens(text), kind = location_kind(kind, token, location_field?, root) do
        %{field: field, token: token, kind: kind}
      end
    end)
  end

  @doc """
  `:ok` when `request` holds no code, else `{:error, message}` naming each token and its field.
  `opts` as `findings/2` takes them.
  """
  @spec check(map(), keyword()) :: :ok | {:error, String.t()}
  def check(request, opts \\ []) do
    case findings(request, opts) do
      [] -> :ok
      findings -> {:error, message(findings, Keyword.get(opts, :workspace_root))}
    end
  end

  # A path or link in a field that may carry a file location: none when it is one under the root,
  # `:outside_workspace` when it is one elsewhere, its kind when it is no file location.
  defp location_kind(kind, token, true = _location_field?, root) when kind in [:path, :link] and is_binary(root) do
    case file_location(token) do
      nil -> kind
      path -> if within?(path, root), do: nil, else: :outside_workspace
    end
  end

  defp location_kind(kind, _token, _location_field?, _root), do: kind

  # The absolute path a word names: itself when it starts with one slash, the path of a `file://`
  # link with no host (or `localhost`), else nil.
  defp file_location("//" <> _rest), do: nil
  defp file_location("/" <> _rest = path), do: path

  defp file_location(word) do
    case URI.parse(word) do
      %URI{scheme: scheme, host: host, path: "/" <> _rest = path} when host in [nil, "", "localhost"] ->
        if String.downcase(scheme) == "file", do: URI.decode(path)

      _uri ->
        nil
    end
  end

  defp within?(path, root) do
    path = Path.expand(path)
    path == root or String.starts_with?(path, String.trim_trailing(root, "/") <> "/")
  end

  defp expand_root(root) when is_binary(root) and root != "", do: Path.expand(root)
  defp expand_root(_root), do: nil

  @doc "The code tokens in `text`, each with its kind, in the order found and without repeats."
  @spec tokens(String.t() | nil) :: [{kind(), String.t()}]
  def tokens(text) when is_binary(text) do
    spans =
      Enum.map(Regex.scan(@backtick_span, text), &{:backticks, hd(&1)}) ++
        Enum.map(Regex.scan(@template_span, text), &{:template, hd(&1)})

    words = for word <- String.split(text), word = trim_word(word), kind = word_kind(word), do: {kind, word}

    Enum.uniq(spans ++ words)
  end

  def tokens(_text), do: []

  @doc """
  `text` with each token of code said in plain words, for the text a Symphony request quotes from
  elsewhere: backticks and template syntax go, a path or file name reads `a file`, a link `a link`,
  a commit hash `a commit`, a branch name `a branch`, and an internal word its plain words (`head`
  reads `latest change`). Nil stays nil.
  """
  @spec scrub(String.t() | nil) :: String.t() | nil
  def scrub(text) when is_binary(text) do
    text
    |> then(&Regex.replace(@template_span, &1, ""))
    |> String.replace("`", "")
    |> then(&Regex.replace(~r/\S+/u, &1, fn token -> scrub_token(token) end))
    |> then(&Regex.replace(~r/[ \t]{2,}/, &1, " "))
    |> then(&Regex.replace(~r/[ \t]+([,.;:!?])/, &1, "\\1"))
    |> String.trim()
  end

  def scrub(nil), do: nil

  defp scrub_token(token) do
    word = trim_word(token)

    case word_kind(word) do
      nil -> token
      kind -> String.replace(token, word, stand_in(kind, word), global: false)
    end
  end

  defp stand_in(:jargon, word), do: word |> String.downcase() |> then(&Map.fetch!(@jargon, &1)) |> same_case(word)
  defp stand_in(kind, _word), do: Map.fetch!(@stand_ins, kind)

  defp same_case(plain, word) do
    if String.first(word) == String.upcase(String.first(word)), do: String.capitalize(plain), else: plain
  end

  @doc """
  The `invalid_human_action` message for `findings`: each token by field, and what to do instead.
  With a `workspace_root`, a finding of a path, file name or link also says how to give a file for
  the Director to open, naming the root.
  """
  @spec message([finding()], String.t() | nil) :: String.t()
  def message(findings, workspace_root) do
    by_field =
      findings
      |> Enum.group_by(& &1.field)
      |> Enum.sort_by(fn {_field, [first | _rest]} -> Enum.find_index(findings, &(&1 == first)) end)
      |> Enum.map_join("; ", fn {field, field_findings} ->
        "`#{field}` has " <> Enum.map_join(field_findings, ", ", &"#{@labels[&1.kind]} #{inspect(&1.token)}")
      end)

    "A decision is read by the Director, who does not read code. #{by_field}. " <>
      "Rewrite it in plain words: say what the thing does, not where it lives or what it is called in the code or inside Symphony. " <>
      "Name a ticket by its identifier and a short name, and a PR as PR #123." <> location_hint(findings, expand_root(workspace_root))
  end

  defp location_hint(findings, root) when is_binary(root) do
    if Enum.any?(findings, &(&1.kind in [:path, :file, :link, :outside_workspace])),
      do:
        " A file for the person to open in a browser or in Finder may go in `why`, `decision.question` or an option's `effect` " <>
          "as an absolute path or file:// link under the workspace root #{root}.",
      else: ""
  end

  defp location_hint(_findings, nil), do: ""

  defp fields(request) do
    options = request |> Map.get(:options) |> List.wrap()

    [
      {"title", Map.get(request, :title)},
      {"decision.question", Map.get(request, :question)},
      {"why", Map.get(request, :why)},
      {"if_unanswered", Map.get(request, :if_unanswered)},
      {"unblocks", Map.get(request, :unblocks)},
      {"decision.recommendation_reason", Map.get(request, :recommendation_reason)}
    ] ++
      Enum.flat_map(Enum.with_index(options), fn {option, index} -> option_fields(option, "decision.options[#{index}]") end)
  end

  defp option_fields(%{} = option, prefix) do
    tradeoffs = option |> Map.get(:tradeoffs) |> List.wrap() |> Enum.with_index()

    [{"#{prefix}.label", Map.get(option, :label)}, {"#{prefix}.effect", Map.get(option, :effect)}] ++
      for({tradeoff, index} <- tradeoffs, do: {"#{prefix}.tradeoffs[#{index}].text", tradeoff_text(tradeoff)})
  end

  defp option_fields(option, prefix) when is_binary(option), do: [{prefix, option}]

  defp tradeoff_text(%{text: text}), do: text
  defp tradeoff_text(_tradeoff), do: nil

  # A word without the punctuation around it: quotes and brackets, and the comma or full stop that
  # ends a clause (`done.` is the word `done`).
  defp trim_word(word) do
    word
    |> String.replace("`", "")
    |> then(&Regex.replace(@leading, &1, ""))
    |> then(&Regex.replace(@trailing, &1, ""))
  end

  defp word_kind(""), do: nil
  # A slash alone between words is no path: GitHub names a called workflow's job `publish / release`.
  defp word_kind("/"), do: nil

  defp word_kind(word) do
    cond do
      Regex.match?(@branch, word) -> :branch
      Regex.match?(@link, word) -> :link
      path?(word) -> :path
      file?(word) -> :file
      Regex.match?(@hash, word) -> :hash
      Map.has_key?(@jargon, String.downcase(word)) -> :jargon
      true -> nil
    end
  end

  # A word with a slash is a path when it reads like one: rooted (`/etc`, `./x`, `~/x`), ending in a
  # slash, deeper than one level, with a segment a word would not have (`_` or `.`), or under a
  # repository's usual top folder (`lib/…`). `and/or` and `client/server` stay words.
  defp path?(word) do
    if String.contains?(word, "/") do
      segments = String.split(word, "/")

      String.starts_with?(word, ["/", "./", "../", "~/"]) or String.ends_with?(word, "/") or length(segments) > 2 or
        Enum.any?(segments, &String.contains?(&1, ["_", ".", "*"])) or hd(segments) in @path_roots
    else
      false
    end
  end

  # A name with an extension: `foo.ex`, `*.liquid`, `.md`, `Request.render`. The extension starts
  # with a letter, so numbers (`1.5`) pass, and the name before it is empty, a wildcard, or at least
  # two characters with a letter, so `e.g.` and `i.e.` pass.
  defp file?(word) do
    case Regex.named_captures(@file_name, word) do
      %{"stem" => ""} -> true
      %{"stem" => stem} -> String.contains?(stem, "*") or (String.length(stem) >= 2 and Regex.match?(~r/[A-Za-z_]/, stem))
      nil -> false
    end
  end
end
