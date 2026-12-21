defmodule AshIntegration.Transport.EgressPropertyTest do
  # Not async: pins the global `:egress` app env.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias AshIntegration.Transport.Egress

  # The reference model: every non-public range as inclusive first/last addresses.
  # Spelled out rather than as CIDRs so it shares no prefix arithmetic with the code.
  @blocked_ipv4 [
    {{0, 0, 0, 0}, {0, 255, 255, 255}},
    {{10, 0, 0, 0}, {10, 255, 255, 255}},
    {{100, 64, 0, 0}, {100, 127, 255, 255}},
    {{127, 0, 0, 0}, {127, 255, 255, 255}},
    {{169, 254, 0, 0}, {169, 254, 255, 255}},
    {{172, 16, 0, 0}, {172, 31, 255, 255}},
    {{192, 0, 0, 0}, {192, 0, 0, 255}},
    {{192, 0, 2, 0}, {192, 0, 2, 255}},
    {{192, 168, 0, 0}, {192, 168, 255, 255}},
    {{198, 18, 0, 0}, {198, 19, 255, 255}},
    {{198, 51, 100, 0}, {198, 51, 100, 255}},
    {{203, 0, 113, 0}, {203, 0, 113, 255}},
    {{224, 0, 0, 0}, {255, 255, 255, 255}}
  ]

  @blocked_ipv6 [
    {"64:ff9b:1::", "64:ff9b:1:ffff:ffff:ffff:ffff:ffff"},
    {"100::", "100::ffff:ffff:ffff:ffff"},
    {"2001::", "2001:0:ffff:ffff:ffff:ffff:ffff:ffff"},
    {"2001:db8::", "2001:db8:ffff:ffff:ffff:ffff:ffff:ffff"},
    {"3fff::", "3fff:fff:ffff:ffff:ffff:ffff:ffff:ffff"},
    {"fc00::", "fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"},
    {"fe80::", "febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff"},
    {"fec0::", "feff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"},
    {"ff00::", "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"}
  ]

  setup do
    original = Application.get_env(:ash_integration, :egress)
    Application.put_env(:ash_integration, :egress, block_private?: true)

    on_exit(fn ->
      if original,
        do: Application.put_env(:ash_integration, :egress, original),
        else: Application.delete_env(:ash_integration, :egress)
    end)
  end

  property "an IPv4 literal is blocked exactly when it lies in a non-public range" do
    check all ipv4 <- ipv4(), max_runs: 1_000 do
      assert blocked?(ntoa(ipv4)) == non_public_ipv4?(ipv4)
    end
  end

  # The HTTP client accepts more than dotted decimal. A spelling Erlang can't parse
  # fails to resolve, which is fine: what matters is that none of them gets through.
  property "no spelling of a non-public IPv4 address gets through" do
    check all {a, b, c, d} = ipv4 <- filter(ipv4(), &non_public_ipv4?/1) do
      number = ipv4_to_integer(ipv4)

      for spelling <- [
            Integer.to_string(number),
            "0x" <> Integer.to_string(number, 16),
            Enum.map_join([a, b, c, d], ".", &("0x" <> Integer.to_string(&1, 16))),
            Enum.map_join([a, b, c, d], ".", &("0" <> Integer.to_string(&1, 8))),
            "#{a}.#{b}.#{c * 256 + d}"
          ] do
        assert {:error, _category, _message} = Egress.pin("http://#{spelling}/hook")
      end
    end
  end

  property "an IPv6 address carrying an IPv4 one gets the IPv4 verdict" do
    check all {a, b, c, d} = ipv4 <- ipv4(),
              rest <- list_of(integer(0..0xFFFF), length: 5),
              max_runs: 500 do
      {hi, lo} = {a * 256 + b, c * 256 + d}

      for {form, address} <- [
            mapped: {0, 0, 0, 0, 0, 0xFFFF, hi, lo},
            translated: {0, 0, 0, 0, 0xFFFF, 0, hi, lo},
            compatible: {0, 0, 0, 0, 0, 0, hi, lo},
            nat64: {0x64, 0xFF9B, 0, 0, 0, 0, hi, lo},
            "6to4": List.to_tuple([0x2002, hi, lo | rest])
          ] do
        assert blocked?("[#{ntoa(address)}]") == non_public_ipv4?(ipv4),
               "#{form} #{ntoa(address)} (#{ntoa(ipv4)})"
      end
    end
  end

  property "a native IPv6 literal is blocked exactly when it lies in a non-public range" do
    check all number <- native_ipv6(), max_runs: 1_000 do
      address = integer_to_ipv6(number)
      expected = Enum.any?(ipv6_ranges(), fn {first, last} -> number in first..last end)

      assert blocked?("[#{ntoa(address)}]") == expected, ntoa(address)
    end
  end

  property "pin/1, validate/1 and internal_host?/1 agree with classify/1 on a literal" do
    check all ipv4 <- ipv4(), port <- integer(1..65_535), path <- string(:alphanumeric) do
      url = "https://#{ntoa(ipv4)}:#{port}/#{path}"

      case Egress.classify(url) do
        :ok ->
          assert Egress.pin(url) == {:ok, url, []}
          assert Egress.validate(url) == :ok
          refute Egress.internal_host?(ntoa(ipv4))

        {:error, :blocked, message} ->
          assert Egress.pin(url) == {:error, :blocked, message}
          assert Egress.validate(url) == {:error, message}
          assert Egress.internal_host?(ntoa(ipv4))
      end
    end
  end

  # ── Generators: biased to range edges, where an off-by-one prefix shows up ──

  defp ipv4 do
    ranges =
      for {first, last} <- @blocked_ipv4, do: {ipv4_to_integer(first), ipv4_to_integer(last)}

    ranges |> near_ranges(0xFFFFFFFF) |> map(&integer_to_ipv4/1)
  end

  # Excludes the prefixes that embed an IPv4 address (covered by their own property).
  defp native_ipv6 do
    embedding = [
      {"::", "::ffff:ffff:ffff"},
      {"::ffff:0:0:0", "::ffff:0:ffff:ffff"},
      {"64:ff9b::", "64:ff9b::ffff:ffff"},
      {"2002::", "2002:ffff:ffff:ffff:ffff:ffff:ffff:ffff"}
    ]

    ipv6_ranges()
    |> near_ranges(2 ** 128 - 1)
    |> filter(fn number ->
      not Enum.any?(embedding, fn {first, last} ->
        number in ipv6_to_integer(first)..ipv6_to_integer(last)
      end)
    end)
  end

  defp near_ranges(ranges, max) do
    edges =
      for {first, last} <- ranges,
          edge <- [first - 1, first, last, last + 1],
          edge in 0..max,
          do: edge

    one_of([
      member_of(edges),
      bind(member_of(ranges), fn {first, last} -> uniform(first, last) end),
      uniform(0, max)
    ])
  end

  # `integer/1` grows with the generation size; an address wants the whole range at once.
  defp uniform(first, last), do: first..last |> integer() |> resize(1_000)

  # ── Helpers ─────────────────────────────────────────────────────────────────

  defp blocked?(host) do
    case Egress.classify("http://#{host}/hook") do
      :ok -> false
      {:error, :blocked, _message} -> true
    end
  end

  defp non_public_ipv4?(ipv4),
    do: Enum.any?(@blocked_ipv4, fn {first, last} -> ipv4 >= first and ipv4 <= last end)

  defp ipv6_ranges do
    for {first, last} <- @blocked_ipv6, do: {ipv6_to_integer(first), ipv6_to_integer(last)}
  end

  defp ipv6_to_integer(text) do
    {:ok, address} = text |> String.to_charlist() |> :inet.parse_ipv6_address()
    address |> Tuple.to_list() |> Integer.undigits(0x10000)
  end

  defp integer_to_ipv6(number), do: digits(number, 0x10000, 8)
  defp integer_to_ipv4(number), do: digits(number, 256, 4)
  defp ipv4_to_integer(ipv4), do: ipv4 |> Tuple.to_list() |> Integer.undigits(256)

  defp digits(number, base, count) do
    digits = Integer.digits(number, base)
    List.to_tuple(List.duplicate(0, count - length(digits)) ++ digits)
  end

  defp ntoa(ipv4) when tuple_size(ipv4) == 4, do: ipv4 |> Tuple.to_list() |> Enum.join(".")

  # Not `:inet.ntoa/1`: it rewrites the second group of a link-local address as a `%zone`.
  defp ntoa(ipv6), do: ipv6 |> Tuple.to_list() |> Enum.map_join(":", &Integer.to_string(&1, 16))
end
