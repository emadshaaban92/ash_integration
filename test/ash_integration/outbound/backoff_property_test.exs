defmodule AshIntegration.Outbound.Delivery.BackoffPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AshIntegration.Outbound.Delivery.Dispatcher
  alias AshIntegration.Outbound.Delivery.Supervisor, as: Stage

  # The jitter is applied AFTER the cap, so a capped delay may exceed `backoff_max_ms`
  # by the jitter ratio. That is deliberate: clamping the jittered value would make
  # half of a fleet's capped retries land on exactly `backoff_max_ms`, together.
  property "the delay is min(base * 2^(attempts - 1), cap), give or take the jitter" do
    check all attempts <- attempts(), max_runs: 500 do
      nominal = nominal_delay(attempts)
      jitter = round(nominal * Stage.backoff_jitter_ratio())

      assert_delay(nominal - jitter, nominal + jitter, fn ->
        Dispatcher.backoff_until(attempts)
      end)
    end
  end

  property "a server-stated delay is honoured exactly, up to the cap" do
    check all attempts <- attempts(),
              retry_after_ms <- one_of([integer(0..600_000), integer(0..(2 ** 64))]) do
      expected = min(retry_after_ms, Stage.backoff_max_ms())

      assert_delay(expected, expected, fn ->
        Dispatcher.backoff_until(attempts, retry_after_ms)
      end)
    end
  end

  # Attempts have no ceiling, so the exponent must survive absurd values.
  defp attempts, do: one_of([integer(1..12), integer(1..1_000_000)])

  defp nominal_delay(attempts) do
    Enum.reduce_while(2..attempts//1, Stage.backoff_base_ms(), fn _attempt, delay ->
      if delay >= Stage.backoff_max_ms(), do: {:halt, delay}, else: {:cont, delay * 2}
    end)
    |> min(Stage.backoff_max_ms())
  end

  # `backoff_until/2` reads the clock itself, so bracket the call.
  defp assert_delay(min_ms, max_ms, fun) do
    before = DateTime.utc_now()
    until = fun.()
    later = DateTime.utc_now()

    assert DateTime.compare(until, DateTime.add(before, min_ms, :millisecond)) != :lt
    assert DateTime.compare(until, DateTime.add(later, max_ms, :millisecond)) != :gt
  end
end
