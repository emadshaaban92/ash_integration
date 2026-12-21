defmodule AshIntegration.LuaSandboxTest do
  use ExUnit.Case, async: true

  alias AshIntegration.Outbound.Delivery.Transform.Runtime.Lua

  describe "execute/2" do
    test "returns the value the exposed transform returns" do
      script = ~S"""
      function transform(event, defaults)
        return {name = event.name, doubled = event.count * 2}
      end
      """

      event_data = %{"name" => "test", "count" => 5}
      assert {:ok, %{"name" => "test", "doubled" => 10}} = Lua.execute(script, event_data)
    end

    test "returns :skip when the source exposes no transform (and no defaults)" do
      script = ~S"""
      local x = 1 + 1
      """

      assert {:ok, :skip} = Lua.execute(script, %{})
    end

    test "returns :skip when transform returns nil" do
      script = ~S"""
      function transform(event, defaults)
        return nil
      end
      """

      assert {:ok, :skip} = Lua.execute(script, %{})
    end

    test "passes the defaults through unchanged when no transform is defined" do
      assert {:ok, %{"method" => "post"}} =
               Lua.execute("-- no-op", %{}, defaults: %{"method" => "post"})
    end

    test "rejects scripts exceeding maximum size" do
      script = String.duplicate("x", 10_241)

      assert {:error, "script exceeds maximum size of 10240 bytes"} =
               Lua.execute(script, %{})
    end

    test "returns error for Lua syntax errors" do
      script = "function transform(event, defaults) return {"
      assert {:error, message} = Lua.execute(script, %{})
      assert is_binary(message)
    end

    test "returns error for Lua runtime errors" do
      script = ~S"""
      function transform(event, defaults)
        error("something went wrong")
      end
      """

      assert {:error, message} = Lua.execute(script, %{})
      assert message =~ "something went wrong"
    end

    @tag timeout: 10_000
    test "returns error when a script runs away (step budget or wall-clock)" do
      script = ~S"""
      function transform(event, defaults)
        while true do end
      end
      """

      assert {:error, message} = Lua.execute(script, %{})
      # Which of the two ceilings trips first depends on the backend's unit (BEAM
      # reductions vs VM instructions) against the config-driven defaults, so this
      # asserts the observable outcome — the delivery parks with a resource-limit
      # message — rather than picking one. `lua_sandbox_limits_test.exs` pins the
      # step budget specifically, under budgets tight enough to make it the winner.
      assert message =~ "exceeded its step budget" or message =~ "timed out"
    end

    test "event data round-trips through Lua" do
      script = ~S"""
      function transform(event, defaults)
        return event
      end
      """

      event_data = %{"id" => "abc", "nested" => %{"key" => "value"}}
      assert {:ok, result} = Lua.execute(script, event_data)
      assert result["id"] == "abc"
      assert result["nested"]["key"] == "value"
    end

    test "stringifies atom keys in event data" do
      script = ~S"""
      function transform(event, defaults)
        return {got_name = event.name}
      end
      """

      event_data = %{name: "test", details: %{status: "active"}}
      assert {:ok, %{"got_name" => "test"}} = Lua.execute(script, event_data)
    end

    test "Lua tables with string keys decode as maps" do
      script = ~S"""
      function transform(event, defaults)
        return {foo = "bar", baz = "qux"}
      end
      """

      assert {:ok, %{"foo" => "bar", "baz" => "qux"}} = Lua.execute(script, %{})
    end

    test "Lua sequential tables decode as ordered lists" do
      script = ~S"""
      function transform(event, defaults)
        return {"a", "b", "c"}
      end
      """

      assert {:ok, ["a", "b", "c"]} = Lua.execute(script, %{})
    end

    test "a result that isn't JSON-shaped is refused, naming the field" do
      for {returned, field, reason} <- [
            {~S|{body = {name = string.sub("مرحبا", 1, 3)}}|, "body.name", "not valid UTF-8"},
            {~S|{body = {"ok", "a\0b"}}|, "body.2", "NUL byte"},
            {"{body = {f = print}}", "body.f", "is not data"},
            {"{body = {[true] = 1}}", "body", "has a key that is not"},
            {~S|{body = {"a", ["1"] = "b"}}|, "body", "same text"},
            {"(function() local t = {} t.self = t return t end)()", "self", "contains itself"},
            {"print", "the returned value", "is not data"}
          ] do
        script = "function transform(event, defaults) return #{returned} end"

        assert {:error, message} = Lua.execute(script, %{})
        assert message =~ "the transform returned a value that can't be delivered: #{field} "
        assert message =~ reason
      end
    end

    test "integer keys decode as a list only when they look like one" do
      for {returned, expected} <- [
            {"{[1] = 'a', [3] = 'c'}", ["a", "c"]},
            {"{[10] = 'a'}", ["a"]},
            {"{[11] = 'a'}", %{"11" => "a"}},
            {"{[1042] = 'a', [7] = 'b'}", %{"1042" => "a", "7" => "b"}},
            {"{[0] = 'z', [1] = 'a'}", %{"0" => "z", "1" => "a"}},
            {"{[-1] = 'z'}", %{"-1" => "z"}}
          ] do
        script = "function transform(event, defaults) return #{returned} end"
        assert Lua.execute(script, %{}) == {:ok, expected}
      end
    end

    test "a table referenced twice is not mistaken for one that contains itself" do
      script = "function transform() local t = {n = 1} return {a = t, b = {t, t}} end"

      assert {:ok, %{"a" => %{"n" => 1}, "b" => [%{"n" => 1}, %{"n" => 1}]}} =
               Lua.execute(script, %{})
    end

    test "an error message is stored as bounded, valid text" do
      for script <- [~S|error("\0\255")|, ~S|error(string.rep("x", 100000))|] do
        assert {:error, message} = Lua.execute(script, %{})
        assert String.valid?(message)
        refute message =~ <<0>>
        assert byte_size(message) < 5_000
      end
    end

    test "Lua arrays of objects decode as a list of maps" do
      script = ~S"""
      function transform(event, defaults)
        return {
          {id = 1, name = "a"},
          {id = 2, name = "b"}
        }
      end
      """

      assert {:ok, [%{"id" => 1, "name" => "a"}, %{"id" => 2, "name" => "b"}]} =
               Lua.execute(script, %{})
    end

    test "sequence order is preserved regardless of insertion order" do
      script = ~S"""
      function transform(event, defaults)
        local r = {}
        r[3] = "third"
        r[1] = "first"
        r[2] = "second"
        return r
      end
      """

      assert {:ok, ["first", "second", "third"]} = Lua.execute(script, %{})
    end

    test "empty Lua table decodes as empty list" do
      script = ~S"""
      function transform(event, defaults)
        return {}
      end
      """

      assert {:ok, []} = Lua.execute(script, %{})
    end

    test "nested tables decode correctly" do
      script = ~S"""
      function transform(event, defaults)
        return {
          items = {"x", "y"},
          meta = {count = 2}
        }
      end
      """

      assert {:ok, result} = Lua.execute(script, %{})
      assert result["items"] == ["x", "y"]
      assert result["meta"] == %{"count" => 2}
    end

    test "objects nested inside sequences decode recursively" do
      script = ~S"""
      function transform(event, defaults)
        return {
          rows = {
            {sku = "A", qty = 1},
            {sku = "B", qty = 2}
          }
        }
      end
      """

      assert {:ok, result} = Lua.execute(script, %{})

      assert result["rows"] == [
               %{"sku" => "A", "qty" => 1},
               %{"sku" => "B", "qty" => 2}
             ]
    end

    test "infinity and NaN are refused rather than sent as strings" do
      for {expression, name} <- [
            {"0/0", "NaN"},
            {"1/0", "infinity"},
            {"math.log(0)", "negative infinity"}
          ] do
        script = """
        function transform(event, defaults)
          return {body = {items = {1, #{expression}}}}
        end
        """

        assert {:error, message} = Lua.execute(script, %{})
        assert message =~ "body.items.2 is #{name}, which has no JSON form"
      end
    end

    test "sandboxed functions raise runtime errors" do
      script = ~S"""
      function transform(event, defaults)
        os.exit(1)
      end
      """

      assert {:error, _message} = Lua.execute(script, %{})
    end
  end
end
