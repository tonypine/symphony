defmodule SymphonyElixir.RemoteRuns.ArtifactCompressionTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RemoteRuns.ArtifactCompression

  @most_bytes 50_000_000

  defp compressed(bytes), do: ArtifactCompression.compress(%{"seq" => 1, "artifact" => Base.encode64(bytes)})
  defp frame(bytes), do: bytes |> :zstd.compress() |> IO.iodata_to_binary()

  test "a session's file, which holds each picture its agent saw several times, goes at the size of its pictures once" do
    pictures = for _ <- 1..4, do: Base.encode64(:crypto.strong_rand_bytes(1_500_000))
    session = Enum.map_join(pictures ++ pictures ++ pictures, "\n", &~s({"data":"#{&1}"}))

    assert %{"seq" => 1, "artifact" => encoded, "artifact_compression" => "zstd"} = compressed(session)
    sent = Base.decode64!(encoded)
    assert byte_size(sent) < 6_200_000
    assert ArtifactCompression.decompress(sent, @most_bytes) == {:ok, session}
  end

  test "an artifact compression makes no smaller, a small one and a report with none go as they are" do
    for bytes <- [:crypto.strong_rand_bytes(200_000), String.duplicate("small ", 1_000)] do
      assert compressed(bytes) == %{"seq" => 1, "artifact" => Base.encode64(bytes)}
    end

    assert ArtifactCompression.compress(%{"seq" => 1, "artifact" => nil}) == %{"seq" => 1, "artifact" => nil}
    assert ArtifactCompression.compress(%{"seq" => 1}) == %{"seq" => 1}
  end

  test "what is not one whole compressed artifact is refused" do
    whole = frame(:crypto.strong_rand_bytes(300_000))
    overwritten = binary_part(whole, 0, 20) <> String.duplicate(<<255>>, byte_size(whole) - 20)

    for damaged <- ["not compressed at all", binary_part(whole, 0, 200_000), overwritten, frame("one") <> frame("two")] do
      assert ArtifactCompression.decompress(damaged, @most_bytes) == {:error, "artifact is not valid zstd"}
    end
  end

  test "an artifact is read no further than the most it may take" do
    bytes = String.duplicate("x", 1_000_000)

    assert {:ok, ^bytes} = ArtifactCompression.decompress(frame(bytes), 1_000_000)

    for most_bytes <- [999_999, 200_000] do
      assert ArtifactCompression.decompress(frame(bytes), most_bytes) == {:error, "artifact is over #{most_bytes} bytes once decompressed"}
    end
  end
end
