defmodule AshIntegration.LuaSandboxPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AshIntegration.Outbound.Delivery.Transform.Limits
  alias AshIntegration.Outbound.Delivery.Transform.Runtime.Lua

  # Small budgets, so a generated runaway ends fast, with a wall clock far above them:
  # a timeout here means a budget failed to stop something.
  @limits %Limits{timeout_ms: 20_000, max_steps: 20_000, max_memory_words: 10_000_000}

  describe "round trip" do
    # The two things a Lua table can't hold are `null` and the difference between an
    # empty object and an empty list. `as_lua_sees_it/1` is exactly those two losses, so
    # any other change to a payload fails here.
    property "a payload survives a transform that returns it" do
      check all event <- object(key(), json()), max_runs: 200 do
        assert Lua.execute("function transform(event) return event end", event) ==
                 {:ok, as_lua_sees_it(event)}
      end
    end

    property "the defaults survive a script that defines no transform" do
      check all defaults <- object(key(), json()) do
        assert Lua.execute("-- no-op", %{}, defaults: defaults) ==
                 {:ok, as_lua_sees_it(defaults)}
      end
    end

    property "a table a script builds keeps every entry" do
      check all items <- list_of(scalar(), max_length: 4),
                fields <- object(string(?a..?z, min_length: 1), scalar()) do
        entries =
          Enum.map(items, &literal/1) ++
            Enum.map(fields, fn {key, value} -> "[#{literal(key)}]=#{literal(value)}" end)

        expected =
          if fields == %{} do
            items
          else
            items
            |> Enum.with_index(1)
            |> Map.new(fn {item, index} -> {Integer.to_string(index), item} end)
            |> Map.merge(fields)
          end

        for table <- [entries, Enum.reverse(Enum.drop(entries, length(items))) ++ items_of(items)] do
          source = "function transform() return {#{Enum.join(table, ",")}} end"
          assert Lua.execute(source, %{}) == {:ok, expected}
        end
      end
    end

    property "a table keyed by id keeps its ids" do
      id = one_of([integer(1_000..9_999), integer(-9_999..0)])

      check all entries <- map(list_of({id, scalar()}, min_length: 1, max_length: 5), &Map.new/1) do
        table = Enum.map_join(entries, ",", fn {id, value} -> "[#{id}]=#{literal(value)}" end)

        assert Lua.execute("function transform() return {#{table}} end", %{}) ==
                 {:ok, Map.new(entries, fn {id, value} -> {Integer.to_string(id), value} end)}
      end
    end

    defp items_of(items), do: Enum.map(items, &literal/1)

    defp as_lua_sees_it(map) when is_map(map) do
      kept =
        for {key, value} <- map, not is_nil(value), into: %{}, do: {key, as_lua_sees_it(value)}

      if kept == %{}, do: [], else: kept
    end

    defp as_lua_sees_it(list) when is_list(list),
      do: for(value <- list, not is_nil(value), do: as_lua_sees_it(value))

    defp as_lua_sees_it(scalar), do: scalar
  end

  describe "fuzzing" do
    property "a script made of plausible statements ends in a deliverable result or an error" do
      check all statements <- list_of(statement(), max_length: 6),
                result <- expression(),
                max_runs: 400 do
        body = Enum.join(statements, "\n")
        source = "function transform(event, defaults)\n#{body}\nreturn #{result}\nend"

        assert_contained(source)
      end
    end

    property "arbitrary text never crashes the sandbox" do
      check all source <-
                  one_of([
                    binary(max_length: 60),
                    string(:printable, max_length: 60),
                    map(list_of(token(), max_length: 25), &Enum.join(&1, " "))
                  ]),
                max_runs: 400 do
        assert Lua.validate(source) == :ok or match?({:error, _message}, Lua.validate(source))
        assert_contained(source)
      end
    end

    property "a script that exhausts its budget never delivers, however it hides the error" do
      check all statements <- list_of(statement(), max_length: 3),
                result <- expression(),
                hide <-
                  member_of([
                    "pcall(burn)",
                    "pcall(pcall, burn)",
                    "xpcall(burn, function(e) return e end)",
                    "pcall(function() pcall(burn) end)"
                  ]) do
        source = """
        local function burn() while true do end end
        function transform(event, defaults)
          #{hide}
          pcall(function() #{Enum.join(statements, "\n")} end)
          return #{result}
        end
        """

        assert {:error, _message} = Lua.execute(source, payload(), nil, @limits)
      end
    end
  end

  # What the resolver relies on: a verdict it can store, whatever the script did. A
  # crash is contained too, but it hides the real diagnostic, so it fails the test.
  defp assert_contained(source) do
    case Lua.execute(source, payload(), payload(), @limits) do
      {:ok, :skip} ->
        :ok

      {:ok, result} ->
        json = Jason.encode!(result)
        assert Jason.decode!(json) == result
        refute json =~ "\\u0000"

      {:error, message} ->
        assert String.valid?(message)
        refute String.contains?(message, <<0>>)
        assert byte_size(message) < 5_000
        refute message =~ "crashed", source
        refute message =~ "timed out", source
    end
  end

  defp payload,
    do: %{
      "id" => "ev-1",
      "name" => "مرحبا",
      "count" => 3,
      "items" => [%{"sku" => "a"}, 2.5, true]
    }

  # ── JSON payloads ───────────────────────────────────────────────────────────

  defp json do
    tree(one_of([scalar(), constant(nil)]), fn child ->
      one_of([list_of(child, max_length: 5), object(key(), child)])
    end)
  end

  # Not `map_of/3`: it gives up when a small generation size repeats a key too often.
  defp object(key, value),
    do: map(list_of({key, value}, max_length: 5), &Map.new/1)

  # Number-like keys must stay object keys, not turn the object into a list.
  defp key, do: one_of([string(:printable, max_length: 8), member_of(["1", "2", "", "nil"])])

  defp scalar do
    one_of([
      text(),
      integer(),
      member_of([2 ** 53 + 1, 2 ** 63 - 1, -(2 ** 63)]),
      float(),
      boolean()
    ])
  end

  defp text, do: map(string(:printable, max_length: 12), &String.replace(&1, <<0>>, ""))

  # Lua source for a scalar. Every byte is escaped, so quoting can't be what breaks.
  defp literal(text) when is_binary(text),
    do: ~s("#{for <<byte <- text>>, do: "\\" <> String.pad_leading("#{byte}", 3, "0")}")

  defp literal(-9_223_372_036_854_775_808), do: "math.mininteger"
  defp literal(scalar), do: to_string(scalar)

  # ── Lua programs ────────────────────────────────────────────────────────────

  defp statement do
    one_of([
      map({name(), expression()}, fn {name, value} -> "local #{name} = #{value}" end),
      map({name(), expression()}, fn {name, value} -> "#{name} = #{value}" end),
      map({place(), expression()}, fn {place, value} -> "#{place} = #{value}" end),
      map({expression(), name(), expression()}, fn {condition, name, value} ->
        "if #{condition} then #{name} = #{value} end"
      end),
      map({name(), expression()}, fn {name, value} ->
        "for i = 1, 5 do #{name} = #{value} end"
      end),
      map(expression(), &"for k, v in pairs(#{&1}) do defaults[k] = v end"),
      map(expression(), &"pcall(function() error(#{&1}) end)"),
      map(expression(), &"error(#{&1})"),
      member_of([
        "while true do end",
        "local function f() return f() + 1 end f()",
        "local s = 'x' while true do s = s .. s end",
        "local t = {} while true do t[#t + 1] = t end",
        "defaults.self = defaults",
        "setmetatable(defaults, {__index = function(t, k) return t[k] end})",
        "string = nil",
        "type = nil"
      ])
    ])
  end

  defp expression do
    tree(atom(), fn child ->
      one_of([
        map({child, operator(), child}, fn {a, op, b} -> "(#{a} #{op} #{b})" end),
        map({unary(), child}, fn {op, a} -> "(#{op} #{a})" end),
        map({function(), list_of(child, max_length: 3)}, fn {function, args} ->
          "#{function}(#{Enum.join(args, ", ")})"
        end),
        map({child, child}, fn {a, b} -> "{#{a}, x = #{b}}" end),
        map({child, child}, fn {a, b} -> "{[#{a}] = #{b}}" end),
        map(child, &"(function() return #{&1} end)()")
      ])
    end)
  end

  defp atom do
    member_of([
      "event",
      "defaults",
      "event.name",
      "event.items",
      "event.missing",
      "a",
      "b",
      "nil",
      "true",
      "0",
      "-1",
      "2",
      "1.5",
      "1e308",
      "math.maxinteger",
      "(0/0)",
      "''",
      "'x'",
      "'%d %s'",
      "'\\0'",
      "'\\255'",
      "{}",
      "rawlen",
      "function() end"
    ])
  end

  defp function do
    member_of(~w(
      tostring tonumber type pairs ipairs next select rawget rawset rawequal rawlen
      setmetatable getmetatable assert error pcall
      string.sub string.rep string.format string.byte string.char string.find
      string.gsub string.match string.gmatch string.upper string.reverse string.len
      table.concat table.insert table.remove table.sort table.unpack
      math.floor math.max math.tointeger math.fmod math.sqrt
      utf8.char utf8.len utf8.offset utf8.codepoint
      os.time os.date datetime.format datetime.to_zone io.write require
    ))
  end

  defp operator, do: member_of(~w(+ - * / // % ^ .. == ~= < <= and or & | << >>))
  defp unary, do: member_of(["-", "not", "#", "~"])
  defp name, do: member_of(~w(a b))

  defp place,
    do: member_of(["defaults.a", "defaults[1]", "defaults[a]", "event.name", "event.items[9]"])

  defp token do
    one_of([
      member_of(~w(function end if then else while do for in return local repeat until goto
                   break and or not ( \) { } [ ] = == .. ... , ; : :: . # ' " [[ ]] -- --[[ \\)),
      atom(),
      function()
    ])
  end
end
