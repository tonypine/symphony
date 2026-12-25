defmodule SymphonyElixir.CodeSpanTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.CodeSpan

  test "a text is one inline code span, whatever backticks it holds" do
    assert CodeSpan.of("a_test.exs") == "`a_test.exs`"
    assert CodeSpan.of("keeps `a` whole") == "``keeps `a` whole``"
    assert CodeSpan.of("`a` and ``b``") == "``` `a` and ``b`` ```"
  end
end
