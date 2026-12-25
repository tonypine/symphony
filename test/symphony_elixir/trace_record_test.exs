defmodule SymphonyElixir.TraceRecordTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.TraceRecord

  defp segment(fields \\ %{}) do
    Map.merge(
      %{"id" => "s1", "name" => "The page", "where" => "web", "exists" => "yes", "evidence" => "web/page.ex:3", "owner" => "none needed", "tested_by" => "page_test"},
      fields
    )
  end

  defp gap(fields \\ %{}) do
    Map.merge(
      %{
        "segment" => "s1",
        "missing" => "the address",
        "would_cause" => "nobody reaches it",
        "suggested_fix" => "a check",
        "severity" => "major",
        "needs_director" => false
      },
      fields
    )
  end

  defp answer(fields \\ %{}), do: Map.merge(%{"segments" => [segment()], "gaps" => [gap()]}, fields)

  test "a trace reads with atom keys and the gap ids Symphony gives" do
    assert {:ok, trace} = TraceRecord.parse(answer(%{"gaps" => [gap(%{"id" => "x9"}), gap(%{"severity" => "minor", "needs_director" => true})]}))

    assert [%{id: "s1", name: "The page", where: "web", exists: "yes", evidence: "web/page.ex:3", owner: "none needed", tested_by: "page_test"}] = trace.segments
    assert [%{id: "g1", segment: "s1", severity: "major", needs_director: false}, %{id: "g2", severity: "minor", needs_director: true}] = trace.gaps
    assert trace.earlier == []
  end

  test "its gap ids go on from the number the caller gives" do
    assert {:ok, %{gaps: [%{id: "g4"}]}} = TraceRecord.parse(answer(), first_gap: 4)
  end

  test "a parsed trace parses again to the same one, and fits the event fields" do
    {:ok, trace} = TraceRecord.parse(answer(%{"earlier" => [%{"id" => "g7", "state" => "partly", "proof" => "c2"}]}))
    assert {:ok, ^trace} = TraceRecord.parse(trace)
    assert Keyword.keys(TraceRecord.event_fields()) |> Enum.sort() == trace |> Map.keys() |> Enum.sort()
  end

  test "a segment that stands is the earlier trace's, whole, and one no earlier trace has is refused" do
    read = segment(%{"id" => "p1", "flagged" => true})
    again = segment(%{"id" => "p2", "evidence" => "read again"})
    opts = [earlier_segments: [read, segment(%{"id" => "p2"})]]

    assert {:ok, %{segments: [stands, %{id: "p2", evidence: "read again"}]}} = TraceRecord.parse(answer(%{"segments" => [%{"id" => "p1", "stands" => true}, again]}), opts)
    assert {:ok, %{segments: [^stands]}} = TraceRecord.parse(answer(%{"segments" => [read]}))

    assert {:error, "an entry of `segments` says that \"p7\" `stands`, and no earlier segment has that id"} =
             TraceRecord.parse(answer(%{"segments" => [%{"id" => "p7", "stands" => true}]}), opts)

    # What nobody makes is a gap however the segment was read.
    unmade = [earlier_segments: [segment(%{"id" => "p1", "exists" => "no", "owner" => nil})]]
    assert {:ok, %{gaps: [%{severity: "major", segment: "p1"}]}} = TraceRecord.parse(%{"segments" => [%{"id" => "p1", "stands" => true}]}, unmade)
  end

  test "a segment that stands takes the fields given beside it, and one to be read again cannot stand" do
    read = segment(%{"id" => "p1", "owner" => "s2", "files" => ["web/page.ex"], "read_again" => false})
    opts = [earlier_segments: [read, segment(%{"id" => "p2", "read_again" => true})]]
    stands = %{"id" => "p1", "stands" => true, "owner" => "c1", "tested_by" => "the reload test"}

    assert {:ok, %{segments: [%{evidence: "web/page.ex:3", owner: "c1", tested_by: "the reload test", files: ["web/page.ex"]}]}} =
             TraceRecord.parse(answer(%{"segments" => [stands], "gaps" => []}), opts)

    assert {:error, "an entry of `segments` says that \"p2\" `stands`, and that one is to be read again"} =
             TraceRecord.parse(answer(%{"segments" => [%{"id" => "p2", "stands" => true}], "gaps" => []}), opts)
  end

  test "the files a segment rests on are read when they are a list of paths, and left out otherwise" do
    for files <- [nil, [], "web", [" "], [3], List.duplicate("web", 61), [String.duplicate("x", 5_000)]] do
      assert {:ok, %{segments: [segment]}} = TraceRecord.parse(answer(%{"segments" => [segment(%{"files" => files})]}))
      refute Map.has_key?(segment, :files)
    end
  end

  describe "a segment nobody owns" do
    test "is a major gap when it does not exist or only in part, whatever the reviewer called it" do
      segments = [
        segment(%{"id" => "s1", "exists" => "no", "owner" => nil}),
        segment(%{"id" => "s2", "exists" => "partly", "owner" => "Nobody."}),
        segment(%{"id" => "s3", "exists" => "no", "owner" => "c2"}),
        segment(%{"id" => "s4", "exists" => "yes", "owner" => nil})
      ]

      assert {:ok, trace} = TraceRecord.parse(answer(%{"segments" => segments, "gaps" => [gap(%{"segment" => "s1", "severity" => "minor"})]}))
      assert [%{id: "g2", segment: "s1", missing: gone}, %{id: "g3", segment: "s2", missing: part}] = TraceRecord.majors(trace)
      assert gone =~ "does not exist"
      assert part =~ "only in part"
    end

    test "is no gap when the reviewer says it needs no owner" do
      segments = [segment(%{"exists" => "partly", "owner" => "none needed"}), segment(%{"id" => "s2", "exists" => "no", "owner" => "None needed."})]
      assert {:ok, %{gaps: []}} = TraceRecord.parse(answer(%{"segments" => segments, "gaps" => []}))
    end

    test "is not said twice when the reviewer found it" do
      segments = [segment(%{"exists" => "no", "owner" => nil})]
      assert {:ok, %{gaps: [%{id: "g1", missing: "the address"}]}} = TraceRecord.parse(answer(%{"segments" => segments}))
    end
  end

  describe "earlier gaps" do
    setup do
      {:ok, %{gaps: gaps}} = TraceRecord.parse(answer(%{"gaps" => [gap(), gap(%{"missing" => "the certificate"}), gap(%{"missing" => "the test"})]}))
      %{gaps: gaps}
    end

    test "each is marked, and one the answer leaves out stays open", %{gaps: gaps} do
      marks = [%{"id" => "g1", "state" => "closed", "proof" => "c3"}, %{"id" => "g2", "state" => "partly", "proof" => "half"}, %{"id" => "g8", "state" => "open", "proof" => "?"}]
      assert {:ok, trace} = TraceRecord.parse(answer(%{"gaps" => [], "earlier" => marks}), earlier: gaps)

      assert [%{id: "g1", state: "closed", missing: "the address"}, %{id: "g2", state: "partly"}, %{id: "g3", state: "open", proof: "The trace did not say."}] = trace.earlier
      assert ["g2", "g3"] = trace |> TraceRecord.open_majors() |> Enum.map(& &1.id)
    end

    test "an answer with the marks alone reads too", %{gaps: gaps} do
      assert {:ok, [%{state: "open"}, _, _]} = TraceRecord.parse_earlier(%{}, gaps)
      assert {:error, "the answer must be a JSON object"} = TraceRecord.parse_earlier("no", gaps)
      assert %{"required" => ["earlier"]} = TraceRecord.earlier_schema()
    end

    test "a trace with none is clean when its own gaps are minor" do
      {:ok, trace} = TraceRecord.parse(answer(%{"gaps" => [gap(%{"severity" => "minor"})]}))
      assert TraceRecord.open_majors(trace) == []
      assert TraceRecord.open_majors(%{"gaps" => [%{"severity" => "major"}]}) == [%{"severity" => "major"}]
      assert TraceRecord.open_majors(%{}) == []
    end
  end

  test "an answer that is no trace is refused, with what is wrong" do
    assert {:error, "a trace must be a JSON object"} = TraceRecord.parse([])
    assert {:error, "`segments` must hold at least one entry"} = TraceRecord.parse(%{})
    assert {:error, "`gaps` must be a list"} = TraceRecord.parse(answer(%{"gaps" => "none"}))
    assert {:error, "an entry of `gaps` must be an object"} = TraceRecord.parse(answer(%{"gaps" => ["none"]}))
    assert {:error, "an entry of `segments` needs a non-empty `name`"} = TraceRecord.parse(answer(%{"segments" => [segment(%{"name" => " "})]}))
    assert {:error, "an entry of `segments` needs `exists` to be one of yes, partly, no"} = TraceRecord.parse(answer(%{"segments" => [segment(%{"exists" => "maybe"})]}))
    assert {:error, "an entry of `gaps` needs `severity` " <> _} = TraceRecord.parse(answer(%{"gaps" => [gap(%{"severity" => "huge"})]}))
    assert {:error, "an entry of `earlier` needs `state` " <> _} = TraceRecord.parse(answer(%{"earlier" => [%{"id" => "g1", "proof" => "x"}]}))
  end

  test "the evidence or the proof left out reads as what could not be read" do
    marks = [%{"id" => "g1", "state" => "closed", "proof" => ""}]
    assert {:ok, trace} = TraceRecord.parse(answer(%{"segments" => [segment(%{"evidence" => nil})], "earlier" => marks}))
    assert [%{evidence: "The reviewer could not read it."}] = trace.segments
    assert [%{state: "closed", proof: "The reviewer could not read it."}] = trace.earlier
  end

  test "nothing is cut: a string or a list over its limit refuses the trace" do
    long = String.duplicate("a", 5_000)
    assert {:ok, %{gaps: [%{missing: ^long}]}} = TraceRecord.parse(answer(%{"gaps" => [gap(%{"missing" => long})]}))

    assert {:error, "an entry of `gaps` holds 5001 characters in `missing`, which may hold at most 5000"} =
             TraceRecord.parse(answer(%{"gaps" => [gap(%{"missing" => long <> "a"})]}))

    assert {:error, "an entry of `segments` holds 1001 characters in `owner`" <> _} = TraceRecord.parse(answer(%{"segments" => [segment(%{"owner" => String.duplicate("a", 1_001)})]}))
    assert {:error, "`gaps` lists 41 entries, and it may list at most 40"} = TraceRecord.parse(answer(%{"gaps" => List.duplicate(gap(), 41)}))
  end

  test "the schema asks for the fields the trace reads" do
    assert %{"required" => ["segments", "gaps"], "properties" => %{"segments" => _, "gaps" => _, "earlier" => _}} = TraceRecord.schema()
  end
end
