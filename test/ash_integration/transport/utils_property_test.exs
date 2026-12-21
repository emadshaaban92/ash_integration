defmodule AshIntegration.Transport.UtilsPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Bitwise

  alias AshIntegration.Transport.Utils

  @suffix "…(truncated)"
  @secret "S3CR3T"

  describe "Kafka partitioning" do
    # From Kafka's own `UtilsTest.testMurmur2`; they vouch for the reference below.
    @kafka_vectors %{
      "21" => -973_932_308,
      "foobar" => -790_332_482,
      "a-little-bit-long-string" => -985_981_536,
      "a-little-bit-longer-string" => -1_486_304_829,
      "lkjh234lh9fiuh90y23oiuhsafujhadof229phr9h19h89h8" => -58_897_971,
      "abc" => 479_470_107
    }

    test "murmur2 and the reference match Kafka's published vectors" do
      for {key, expected} <- @kafka_vectors do
        assert signed(Utils.murmur2(key)) == expected
        assert java_murmur2(key) == expected
      end
    end

    property "murmur2 matches the Java algorithm for any key" do
      check all key <- binary(), max_runs: 500 do
        assert signed(Utils.murmur2(key)) == java_murmur2(key)
      end
    end

    property "a key maps to the partition the Java client picks" do
      check all key <- binary(), count <- integer(1..10_000) do
        partition = Utils.partition_for(key, count)

        assert partition in 0..(count - 1)
        assert partition == rem(java_murmur2(key) &&& 0x7FFFFFFF, count)
      end
    end
  end

  describe "dedup_keep_last/1" do
    property "keeps each name's last value, in the order those values appeared" do
      check all headers <- list_of({header_name(), string(:alphanumeric)}) do
        indexed = Enum.with_index(headers)

        expected =
          for {{name, _value} = header, index} <- indexed,
              not Enum.any?(indexed, fn {{other, _}, later} ->
                later > index and String.downcase(other) == String.downcase(name)
              end),
              do: header

        assert Utils.dedup_keep_last(headers) == expected
        assert Utils.dedup_keep_last(expected) == expected
      end
    end

    # A small name pool in random case, so collisions are the norm.
    defp header_name, do: bind(member_of(~w(accept x-event-id x-a x-b)), &random_case/1)
  end

  describe "redaction" do
    property "a sensitive header's value never survives, whatever the name's case" do
      check all name <- bind(sensitive_name(), &random_case/1),
                others <-
                  optional_map(%{
                    "accept" => string(:alphanumeric),
                    "x-event-type" => string(:alphanumeric)
                  }) do
        descriptor = %{"url" => "https://x", "headers" => Map.put(others, name, @secret)}

        assert Utils.redact_descriptor(descriptor) == %{
                 "url" => "https://x",
                 "headers" => Map.put(others, name, "[REDACTED]")
               }
      end
    end

    property "a secret header echoed in a response body is masked, however it is rendered" do
      check all name <- bind(member_of(echoed_names()), &random_case/1),
                value <- secret_value(),
                rendered <- member_of(renderings(name, value)),
                before <- string(:alphanumeric),
                rest <- string(:alphanumeric),
                max_runs: 500 do
        body = "#{before} #{rendered}\n#{rest}"

        for mask <- [
              &Utils.mask_response_body/1,
              &Utils.redact_response_body/1,
              &Utils.mask_and_cap_response_body/1
            ] do
          masked = mask.(body)

          refute masked =~ @secret
          assert String.starts_with?(masked, before)
          assert String.ends_with?(masked, "\n" <> rest)
          assert mask.(masked) == masked
        end
      end
    end

    defp sensitive_name do
      one_of([
        member_of(~w(authorization proxy-authorization cookie set-cookie x-signature
                     signature x-api-key api-key x-auth-token)),
        map({string(?a..?z), member_of(~w(secret token password)), string(?a..?z)}, fn
          {prefix, word, suffix} -> "#{prefix}-#{word}-#{suffix}"
        end)
      ])
    end

    defp echoed_names,
      do: ~w(authorization proxy-authorization cookie x-signature x-api-key x-auth-token)

    # Printable, and possibly holding quotes and backslashes — which JSON escapes.
    defp secret_value do
      map({string(:ascii, max_length: 5), string(:ascii, max_length: 5)}, fn {before, rest} ->
        before <> @secret <> rest
      end)
    end

    defp renderings(name, value) do
      quoteless = String.replace(value, "\"", "")

      [
        "#{name}: #{quoteless}",
        "#{name}=#{quoteless}",
        ~s({"#{name}":#{Jason.encode!(value)}}),
        ~s({"#{name}": #{Jason.encode!(value)}, "ok": true}),
        # Go's `http.Header`, and most echo services built on it.
        ~s({"#{name}":[#{Jason.encode!(value)}]}),
        # Ruby's `Hash#inspect`.
        ~s({"#{name}"=>#{Jason.encode!(value)}}),
        ~s({"#{name}" => [#{Jason.encode!(value)}]})
      ]
    end
  end

  describe "stored strings" do
    # Postgres rejects invalid UTF-8 and NUL bytes. A rejected bookkeeping write leaves
    # the delivery `:scheduled`, so the target receives it again on every lease expiry.
    property "a response body is always storable and never over its cap" do
      check all body <- response_body(), max_runs: 300 do
        for {store, cap} <- [
              {&Utils.redact_response_body/1, 4_096},
              {&Utils.mask_and_cap_response_body/1, 64 * 1_024}
            ] do
          stored = store.(body)

          assert storable?(stored)
          assert byte_size(stored) <= cap + byte_size(@suffix)
        end

        assert storable?(Utils.body_to_string(body))
      end
    end

    property "a storable body under the cap is stored verbatim; a longer one keeps its start" do
      check all char <- member_of(["x", "é", "م", "🙂"]),
                lead <- integer(0..3),
                count <- integer(0..6_000) do
        body = String.duplicate("x", lead) <> String.duplicate(char, count)
        stored = Utils.redact_response_body(body)

        if byte_size(body) <= 4_096 do
          assert stored == body
        else
          kept = String.replace_suffix(stored, @suffix, "")

          assert stored == kept <> @suffix
          assert String.starts_with?(body, kept)
          # Gives up at most the one character that straddles the cap.
          assert byte_size(kept) > 4_096 - byte_size(char)
        end
      end
    end

    property "scrub_reason/1 gives a storable, bounded string for any term" do
      check all reason <- one_of([term(), response_body(), {term(), response_body()}]) do
        scrubbed = Utils.scrub_reason(reason)

        assert storable?(scrubbed)
        assert byte_size(scrubbed) <= 300 + byte_size(@suffix)
      end
    end

    property "scrub_reason/1 never prints what is nested inside a compound term" do
      check all wrap <-
                  member_of([
                    &%{token: &1},
                    &{:error, %{token: &1}},
                    &{:error, {:auth, &1}},
                    &[[&1]],
                    &%URI{userinfo: &1},
                    &%RuntimeError{message: &1}
                  ]),
                rest <- string(:printable) do
        refute Utils.scrub_reason(wrap.(@secret <> rest)) =~ @secret
      end
    end

    # Around both caps, in every shape a target might send: multi-byte text, arbitrary
    # binary, and NULs. Repeated from a short seed so generation stays cheap.
    defp response_body do
      seed = one_of([string(:printable, min_length: 1), binary(min_length: 1), constant("a\0b")])

      map(
        {integer(0..3), seed, one_of([integer(0..400), integer(4_000..70_000)])},
        fn {lead, seed, size} ->
          copies = div(size, byte_size(seed)) + 1
          String.duplicate("x", lead) <> String.duplicate(seed, copies)
        end
      )
    end

    defp storable?(string), do: String.valid?(string) and not String.contains?(string, <<0>>)
  end

  describe "wire helpers" do
    property "build_url/2 joins with exactly one slash" do
      check all base <- string(:alphanumeric, min_length: 1),
                path <- string(:alphanumeric, min_length: 1),
                trailing <- string([?/], max_length: 3),
                leading <- string([?/], max_length: 3) do
        assert Utils.build_url("https://#{base}#{trailing}", leading <> path) ==
                 "https://#{base}/#{path}"
      end
    end

    property "parse_brokers/1 recovers every host and port, defaulting to 9092" do
      check all brokers <-
                  list_of(
                    {string([?a..?z, ?0..?9, ?., ?-], min_length: 1),
                     one_of([constant(nil), integer(1..65_535)])}
                  ) do
        texts = for {host, port} <- brokers, do: if(port, do: "#{host}:#{port}", else: host)
        expected = for {host, port} <- brokers, do: {String.to_charlist(host), port || 9092}

        assert Utils.parse_brokers(texts) == expected
      end
    end

    @tag :capture_log
    property "strip_pinned_req_options/1 drops exactly the pinned options" do
      check all options <-
                  list_of({member_of([:redirect, :retry, :plug, :headers]), integer()}) do
        assert Utils.strip_pinned_req_options(options) ==
                 Enum.reject(options, fn {name, _value} -> name in [:redirect, :retry] end)
      end
    end
  end

  # ── Shared ──────────────────────────────────────────────────────────────────

  defp random_case(name) do
    name
    |> String.graphemes()
    |> Enum.map(&member_of([&1, String.upcase(&1)]))
    |> fixed_list()
    |> map(&Enum.join/1)
  end

  # `org.apache.kafka.common.utils.Utils.murmur2`, transliterated line by line on
  # Java's signed 32-bit ints.
  defp java_murmur2(data) do
    m = 0x5BD1E995
    length = byte_size(data)
    aligned = length &&& bnot(3)
    byte = fn index -> :binary.at(data, index) end

    h =
      Enum.reduce(0..(aligned - 1)//4, signed(bxor(0x9747B28C, length)), fn i, h ->
        k = byte.(i) + (byte.(i + 1) <<< 8) + (byte.(i + 2) <<< 16) + (byte.(i + 3) <<< 24)
        k = signed(signed(k) * m)
        k = bxor(k, unsigned_shift(k, 24))
        k = signed(k * m)
        bxor(signed(h * m), k)
      end)

    h = if rem(length, 4) >= 3, do: bxor(h, signed(byte.(aligned + 2) <<< 16)), else: h
    h = if rem(length, 4) >= 2, do: bxor(h, byte.(aligned + 1) <<< 8), else: h
    h = if rem(length, 4) >= 1, do: signed(bxor(h, byte.(aligned)) * m), else: h

    h = bxor(h, unsigned_shift(h, 13))
    h = signed(h * m)
    bxor(h, unsigned_shift(h, 15))
  end

  defp signed(int) do
    <<signed::signed-32>> = <<int::32>>
    signed
  end

  defp unsigned_shift(int, by), do: (int &&& 0xFFFFFFFF) >>> by
end
