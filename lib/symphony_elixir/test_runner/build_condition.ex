defmodule SymphonyElixir.TestRunner.BuildCondition do
  @moduledoc """
  Whether a build condition holds on this machine: Go's `//go:build` line and Swift's `#if`, names
  joined with `&&`, `||`, `!` and parentheses. A name Symphony cannot tell (a build tag a command may
  set, `canImport(X)`) leaves the whole unknown unless the rest decides it.
  """

  @token ~r/&&|\|\||!(?!=)|\w+\([^()]*\)|[\w.]+|[()]|\S/

  @doc "Whether `condition` holds, `holds?` saying it of each name in it; nil when that is not known."
  @spec evaluate(String.t(), (String.t() -> boolean() | nil)) :: boolean() | nil
  def evaluate(condition, holds?) when is_binary(condition) and is_function(holds?, 1) do
    case @token |> Regex.scan(condition) |> List.flatten() |> any(holds?) do
      {value, []} -> value
      {_value, _rest} -> nil
    end
  end

  defp any(tokens, holds?) do
    case all(tokens, holds?) do
      {left, ["||" | rest]} ->
        {right, rest} = any(rest, holds?)
        {either(left, right), rest}

      done ->
        done
    end
  end

  defp all(tokens, holds?) do
    case one(tokens, holds?) do
      {left, ["&&" | rest]} ->
        {right, rest} = all(rest, holds?)
        {negate(either(negate(left), negate(right))), rest}

      done ->
        done
    end
  end

  defp one(["!" | rest], holds?) do
    {value, rest} = one(rest, holds?)
    {negate(value), rest}
  end

  defp one(["(" | rest], holds?) do
    case any(rest, holds?) do
      {value, [")" | rest]} -> {value, rest}
      _unclosed -> {nil, ["("]}
    end
  end

  defp one([name | rest], holds?), do: {holds?.(name), rest}
  defp one([], _holds?), do: {nil, []}

  defp either(left, right) do
    cond do
      left == true or right == true -> true
      left == false and right == false -> false
      true -> nil
    end
  end

  defp negate(nil), do: nil
  defp negate(value), do: not value
end
