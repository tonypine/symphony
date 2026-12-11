defmodule SymphonyElixir.TestSupport.ReviewTrace do
  @moduledoc "A trace that leaves no gap, as a reviewer's approve carries one."

  @spec trace() :: map()
  def trace do
    %{
      "segments" => [
        %{
          "id" => "p1",
          "name" => "The change",
          "where" => "this repository",
          "exists" => "yes",
          "evidence" => "Read the diff.",
          "owner" => "none needed",
          "tested_by" => "Its unit test."
        }
      ],
      "gaps" => []
    }
  end

  @doc "The trace with one gap of `severity`."
  @spec trace_with_gap(String.t()) :: map()
  def trace_with_gap(severity \\ "major") do
    Map.put(trace(), "gaps", [
      %{
        "segment" => "p1",
        "missing" => "The runner never gets the key.",
        "would_cause" => "The run stops.",
        "suggested_fix" => "Grant the key at dispatch.",
        "severity" => severity,
        "needs_director" => false
      }
    ])
  end

  @doc "The trace as a parsed verdict holds it."
  @spec parsed(map()) :: SymphonyElixir.TraceRecord.trace()
  def parsed(trace \\ trace()) do
    {:ok, parsed} = SymphonyElixir.TraceRecord.parse(trace)
    parsed
  end

  @spec json() :: String.t()
  def json, do: Jason.encode!(trace())
end
