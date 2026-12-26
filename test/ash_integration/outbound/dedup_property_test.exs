defmodule AshIntegration.Outbound.Delivery.DedupPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AshIntegration.Outbound.Delivery.Dedup

  # A collision here silently drops a real change; an unstable hash sends a duplicate.
  property "two bodies hash the same exactly when they are the same value" do
    check all {a, b} <- body_pair(), max_runs: 300 do
      assert Dedup.hash(a) == Dedup.hash(b) == (a === b)
    end
  end

  property "the hash is the SHA-256 of the body's JSON with sorted keys" do
    check all body <- json() do
      json = body |> sort_keys() |> Jason.encode!()
      assert Dedup.hash(body) == Base.encode16(:crypto.hash(:sha256, json), case: :lower)
    end
  end

  # Beyond 32 keys the VM stops iterating a map in key order, so only a large map can
  # tell a sorting encoder from one that got lucky.
  property "key order does not matter, however the map was built" do
    check all pairs <-
                uniq_list_of({string(:printable, length: 8), scalar()},
                  uniq_fun: &elem(&1, 0),
                  min_length: 33,
                  max_length: 60
                ) do
      forward = Map.new(pairs)
      json = Jason.encode!(sort_keys(forward))

      assert Dedup.hash(forward) == Dedup.hash(Map.new(Enum.reverse(pairs)))
      assert Dedup.hash(forward) == Base.encode16(:crypto.hash(:sha256, json), case: :lower)
    end
  end

  property "a body hashes the same after a round trip through its stored JSON" do
    check all body <- json() do
      assert body |> Jason.encode!() |> Jason.decode!() |> Dedup.hash() == Dedup.hash(body)
    end
  end

  # ── Generators ──────────────────────────────────────────────────────────────

  defp json do
    tree(scalar(), fn child ->
      one_of([list_of(child, max_length: 5), object(key(), child)])
    end)
  end

  # Not `map_of/3`: it gives up when a small generation size repeats a key too often.
  defp object(key, value),
    do: map(list_of({key, value}, max_length: 5), &Map.new/1)

  defp key, do: string(:printable, max_length: 8)

  defp scalar do
    one_of([
      string(:printable, max_length: 12),
      integer(),
      float(),
      boolean(),
      constant(nil),
      # Collision bait: values whose text could be mistaken for one another.
      member_of(["", "1", "null", "true", 1, 1.0, 0, 0.0, "{}", "[]", "\"", "\\"])
    ])
  end

  # Independent bodies almost never collide, so most pairs are near misses.
  defp body_pair do
    one_of([
      {json(), json()},
      map(json(), &{&1, &1}),
      bind(json(), fn body -> {constant(body), near_miss(body)} end),
      {scalar(), scalar()}
    ])
  end

  defp near_miss(body) do
    wrappers = [[body], %{"" => body}, [body, nil], inspect(body), Jason.encode!(body)]

    changed =
      case body do
        map when is_map(map) ->
          [Map.put(map, "extra", nil), Map.to_list(map) |> Enum.map(&Tuple.to_list/1)]

        list when is_list(list) ->
          [Enum.reverse(list), [list | list], List.flatten(list), Enum.drop(list, 1)]

        integer when is_integer(integer) ->
          [integer * 1.0, Integer.to_string(integer), integer + 1]

        _other ->
          [nil, [], %{}]
      end

    member_of(wrappers ++ changed)
  end

  defp sort_keys(map) when is_map(map) do
    map
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {key, value} -> {key, sort_keys(value)} end)
    |> Jason.OrderedObject.new()
  end

  defp sort_keys(list) when is_list(list), do: Enum.map(list, &sort_keys/1)
  defp sort_keys(scalar), do: scalar
end
