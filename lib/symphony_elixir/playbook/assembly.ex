defmodule SymphonyElixir.Playbook.Assembly do
  @moduledoc """
  Expands the `{% render "playbook" %}` line of a repo `WORKFLOW.md` body into the
  prompt text it stands for, before Solid parses the template.

  The line becomes Symphony's playbook partials (`SymphonyElixir.Playbook.aggregate/0`)
  merged with the repo's instruction files, the `NNN-name.md` files in its
  instructions directory (`.symphony/instructions` unless the front matter's
  `playbook.instructions` names another), ordered by number. A partial sits on its
  slot, and a file whose number equals a slot comes right after that partial. Sections
  are joined by a blank line, and each file's text goes in as written, so it sees
  the same Liquid variables as the rest of the body.

  The sections that say the same thing for every ticket come first, in slot order, then the
  `{{ ticket_marker }}` variable on its own line, then the sections that read the ticket (a partial that
  takes `issue` or `attempt`, a file that names one of the ticket's variables in a Liquid tag),
  in slot order too. What stands before the marker is the same text for every ticket of a repo
  and run kind, so a harness can send it once as a system prompt and reuse it from its cache
  (`SymphonyElixir.PromptBuilder.split/1`). The prompt builder gives the variable a value no
  ticket's text can hold, and writes `ticket_marker/0` where it stood.

  The front matter's `playbook` map, which stays in the protected `WORKFLOW.md`, can
  move a partial to another slot, add one the aggregate leaves out, or drop one with
  `false` (`partials`), and names the lock file `dependency_guardrail` cites
  (`lockfile`; without it that partial is left out). A body without the line is
  returned as it is.

  An instruction file that names a tool Symphony does not have (`{{ "run_tsts" | tool_name }}`),
  or gives a tool filter anything but a quoted name, is refused with the file and the name. One
  that writes a tool's name in backticks with no filter loads, and the load logs where.

  The expansion reads no file itself: the caller passes the directory's files, read
  from disk next to the `WORKFLOW.md` or from the git ref the workflow comes from (see
  `SymphonyElixir.WorkflowSource`).
  """

  require Logger

  alias SymphonyElixir.Playbook
  alias SymphonyElixir.ToolNames

  @directive ~s({% render "playbook" %})
  @default_instructions_dir ".symphony/instructions"
  @settings_keys ~w(instructions lockfile partials)
  @instruction_file ~r/\A(\d+)-[^\/]+\.md\z/
  @left_trimmed ~w(ticket_types)
  @ticket_marker "<!-- symphony:ticket -->"
  @ticket_vars ~w(issue attempt pr reviewer_comments ci_failure pr_conflict)
  @ticket_tag Regex.compile!("\\{[{%][^}]*\\b(" <> Enum.join(@ticket_vars, "|") <> ")\\b")

  # The Liquid filters that name a tool, and the kind of marker each stands for (`SymphonyElixir.ToolNames`).
  @tool_filters %{"tool_name" => "tool", "tool_family" => "tool_family"}
  @backticked_word ~r/`([a-z0-9_]+)`/

  @type instruction_files :: [{String.t(), String.t()}]
  @type reader :: (String.t() -> {:ok, instruction_files()} | {:error, term()})

  @doc "The body line that expands to the playbook."
  @spec directive() :: String.t()
  def directive, do: @directive

  @doc "Whether `line` is the playbook line, apart from surrounding whitespace."
  @spec directive?(String.t()) :: boolean()
  def directive?(line) when is_binary(line), do: String.trim(line) == @directive

  @doc "The line a built prompt carries between what is the same for every ticket and what reads the ticket."
  @spec ticket_marker() :: String.t()
  def ticket_marker, do: @ticket_marker

  @doc "The instructions directory the `playbook` settings name, relative to the `WORKFLOW.md`."
  @spec instructions_dir(map()) :: String.t()
  def instructions_dir(settings) when is_map(settings), do: Map.get(settings, "instructions", @default_instructions_dir)

  @doc "Whether a file in the instructions directory is an instruction file (`NNN-name.md`)."
  @spec instruction_file?(String.t()) :: boolean()
  def instruction_file?(name) when is_binary(name), do: Regex.match?(@instruction_file, name)

  @doc "Checks the front matter's `playbook` map; returns a message for the first problem."
  @spec validate_settings(term()) :: :ok | {:error, String.t()}
  def validate_settings(nil), do: :ok

  def validate_settings(settings) when is_map(settings) do
    case Map.keys(settings) -- @settings_keys do
      [] ->
        with :ok <- validate_instructions(Map.get(settings, "instructions")),
             :ok <- validate_lockfile(Map.get(settings, "lockfile")) do
          validate_partials(Map.get(settings, "partials"))
        end

      [key | _rest] ->
        {:error, "playbook supports only `instructions`, `lockfile` and `partials`, not `#{key}`"}
    end
  end

  def validate_settings(_settings), do: {:error, "playbook must be a map"}

  defp validate_instructions(nil), do: :ok

  defp validate_instructions(dir) when is_binary(dir) do
    if String.trim(dir) != "" and Path.type(dir) == :relative and ".." not in Path.split(dir),
      do: :ok,
      else: {:error, "playbook.instructions must be a directory inside the repo, relative to WORKFLOW.md"}
  end

  defp validate_instructions(_dir), do: {:error, "playbook.instructions must be a string"}

  defp validate_lockfile(nil), do: :ok

  # The name goes into a Liquid string literal, which has no escapes.
  defp validate_lockfile(lockfile) when is_binary(lockfile) do
    if String.trim(lockfile) != "" and not String.contains?(lockfile, ["\"", "\n", "{", "}", "%"]),
      do: :ok,
      else: {:error, "playbook.lockfile must be a file name without quotes or braces"}
  end

  defp validate_lockfile(_lockfile), do: {:error, "playbook.lockfile must be a string"}

  defp validate_partials(nil), do: :ok

  defp validate_partials(partials) when is_map(partials) do
    case Enum.find(partials, fn {name, slot} -> name not in Playbook.names() or not slot?(slot) end) do
      nil ->
        :ok

      {name, _slot} ->
        if name in Playbook.names(),
          do: {:error, "playbook.partials.#{name} must be a slot number or false"},
          else: {:error, "playbook.partials names unknown partial `#{name}`"}
    end
  end

  defp validate_partials(_partials), do: {:error, "playbook.partials must be a map of partial names to slot numbers or false"}

  defp slot?(slot), do: slot == false or (is_integer(slot) and slot >= 0)

  @doc """
  Expands every playbook line in `body_lines`, reading the instruction files with
  `read_instructions` only when there is one.

  `aggregate` defaults to `SymphonyElixir.Playbook.aggregate/0`.
  """
  @spec expand([String.t()], map(), reader(), [{String.t(), non_neg_integer()}]) ::
          {:ok, [String.t()]} | {:error, term()}
  def expand(body_lines, settings, read_instructions, aggregate \\ Playbook.aggregate())
      when is_list(body_lines) and is_map(settings) and is_function(read_instructions, 1) do
    if Enum.any?(body_lines, &directive?/1) do
      with {:ok, playbook} <- render(settings, read_instructions, aggregate) do
        {:ok, Enum.map(body_lines, &if(directive?(&1), do: playbook, else: &1))}
      end
    else
      {:ok, body_lines}
    end
  end

  defp render(settings, read_instructions, aggregate) do
    dir = instructions_dir(settings)

    with {:ok, files} <- read_files(read_instructions, dir),
         :ok <- reject_nested_directive(files, dir),
         :ok <- reject_unknown_tools(files, dir) do
      sections = partial_sections(settings, aggregate) ++ file_sections(files)
      {ticket, static} = sections |> Enum.sort() |> Enum.split_with(&ticket_section?/1)

      {:ok, Enum.map_join(static ++ marker(static, ticket) ++ ticket, "\n\n", fn {_slot, _order, _name, text} -> text end)}
    end
  end

  # The marker stands between the two parts only when there are two: a playbook whose sections all
  # read the ticket, or none of them, is one text.
  defp marker([_ | _], [_ | _]), do: [{nil, nil, nil, "{{ ticket_marker }}"}]
  defp marker(_static, _ticket), do: []

  # A partial reads the ticket when it takes one of the ticket's variables; a file, when a Liquid
  # tag of its text names one.
  defp ticket_section?({_slot, 0, name, _text}), do: Enum.any?(Playbook.vars(name), &(&1 in @ticket_vars))
  defp ticket_section?({_slot, 1, _name, text}), do: Regex.match?(@ticket_tag, text)

  defp read_files(read_instructions, dir) do
    case read_instructions.(dir) do
      {:ok, files} -> {:ok, Enum.filter(files, fn {name, _body} -> instruction_file?(name) end)}
      {:error, reason} -> {:error, {:workflow_instructions_error, dir, reason}}
    end
  end

  # The expanded text is parsed again from a snapshot, where a second expansion would
  # read no files.
  defp reject_nested_directive(files, dir) do
    case Enum.find(files, fn {_name, body} -> body |> String.split(~r/\R/) |> Enum.any?(&directive?/1) end) do
      nil -> :ok
      {name, _body} -> {:error, {:workflow_instructions_error, dir, {:playbook_line_in_instruction_file, name}}}
    end
  end

  # A file names a tool of Symphony's with `{{ "run_tests" | tool_name }}`, or a family of them with
  # `{{ "linear_" | tool_family }}` (`SymphonyElixir.ToolNames.liquid_filters/1`). Each file is
  # read as the Liquid it is, so the load and the render judge the same tags. A filter given no
  # tool of Symphony's, or anything but a quoted name (a variable, another filter's output), is
  # refused here, where the file is known: the render would only know its line in the assembled
  # prompt, and would fail every run of the repository. A file that is not Liquid is the render's
  # to refuse.
  defp reject_unknown_tools(files, dir) do
    parsed = for {file, body} <- files, {:ok, template} <- [Solid.parse(body)], do: {file, nodes(template.parsed_template)}

    problems =
      for {file, nodes} <- parsed,
          %{filters: filters, argument: argument} <- nodes,
          {%Solid.Filter{function: filter}, place} <- Enum.with_index(filters),
          is_map_key(@tool_filters, filter),
          problem = tool_filter_problem(filter, if(place == 0, do: argument)),
          do: {file, problem}

    case problems do
      [] -> warn_of_unfiltered_tools(parsed, dir)
      [{file, problem} | _rest] -> {:error, {:workflow_instructions_error, dir, {:unknown_tool, file, "#{file} #{problem}"}}}
    end
  end

  # A file written before the filters names a tool as Symphony defines it, in backticks
  # (`run_tests`): the prompt prints it as written, and a harness that spells the tool another way
  # gives its agent a name it cannot call. The tools are known, so each such name is a lookup:
  # the load says where they are, and changes nothing.
  defp warn_of_unfiltered_tools(parsed, dir) do
    unfiltered =
      for {file, nodes} <- parsed,
          %Solid.Text{text: text, loc: %{line: first_line}} <- nodes,
          {line, offset} <- text |> String.split("\n") |> Enum.with_index(),
          [_quoted, name] <- Regex.scan(@backticked_word, line),
          ToolNames.tool?(name),
          do: "#{file}:#{first_line + offset} #{name}"

    if unfiltered != [] do
      Logger.warning(
        "Workflow instructions name Symphony tools without the tool_name filter, so a run reads them as written whatever its harness calls them dir=#{dir} names=#{Enum.join(unfiltered, ", ")}"
      )
    end

    :ok
  end

  # What a tool filter is given: the tag's own value when it is the first filter, nothing a load
  # can read (nil) after another filter.
  defp tool_filter_problem(filter, %Solid.Literal{value: name}) when is_binary(name),
    do: if(ToolNames.marker_names_tool?(Map.fetch!(@tool_filters, filter), name), do: nil, else: "names `#{name}`, which is no tool of Symphony's")

  defp tool_filter_problem(filter, _not_a_quoted_name), do: "gives `#{filter}` something other than a quoted name, so no load can tell the tool it names"

  # Every node of a parsed template, at any depth: its texts, its objects (`{{ ... }}`) and its tags,
  # with what each holds.
  defp nodes(%_{} = node), do: [node | node |> Map.from_struct() |> Map.values() |> nodes()]
  defp nodes(%{} = map), do: map |> Map.values() |> nodes()
  defp nodes(list) when is_list(list), do: Enum.flat_map(list, &nodes/1)
  defp nodes(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> nodes()
  defp nodes(_leaf), do: []

  defp partial_sections(settings, aggregate) do
    lockfile = Map.get(settings, "lockfile")

    aggregate
    |> Map.new()
    |> Map.merge(Map.get(settings, "partials") || %{})
    |> Enum.flat_map(fn
      {name, slot} when is_integer(slot) -> render_line(name, slot, lockfile)
      {_name, false} -> []
    end)
  end

  defp render_line(name, slot, lockfile) do
    vars = Playbook.vars(name)

    if "lockfile" in vars and is_nil(lockfile) do
      []
    else
      args = Enum.map_join(vars, fn var -> ", " <> arg(var, lockfile) end)
      [{slot, 0, name, ~s({#{open_tag(name)} render "#{name}") <> args <> " %}"}]
    end
  end

  # `ticket_types` renders nothing for a ticket it doesn't apply to and starts each branch with
  # its own blank line, so its tag trims the blank line before it and that ticket's prompt is
  # unchanged.
  defp open_tag(name) when name in @left_trimmed, do: "%-"
  defp open_tag(_name), do: "%"

  defp arg("lockfile", lockfile), do: ~s(lockfile: "#{lockfile}")
  defp arg(var, _lockfile), do: "#{var}: #{var}"

  defp file_sections(files) do
    for {name, body} <- files do
      [_name, number] = Regex.run(@instruction_file, name)
      {String.to_integer(number), 1, name, String.trim(body)}
    end
  end
end
