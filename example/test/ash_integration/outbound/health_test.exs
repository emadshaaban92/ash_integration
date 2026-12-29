defmodule Example.Outbound.HealthTest do
  @moduledoc """
  DB-backed coverage for derived suspension (`design/connection-health.md`): the
  recompute trip signal (§5), the "no park drain" behavior on suspend, and the bounded
  recovery probe (§7). Suspension is recomputed from the delivery `Log` ("no success
  among the last N transport/response outcomes"); the probe delegates promotion to the
  scheduler so it inherits every ordering gate (including the `{scheduled,failed}` lane
  invariant of `design/delivery-retry-model.md`).
  """
  use Example.DataCase, async: false

  alias AshIntegration.Outbound.Delivery.Health
  alias AshIntegration.Outbound.Delivery.Scheduler
  alias Example.Outbound.{Connection, Log, Subscription}

  setup do
    %{connection: create_connection!(create_user!())}
  end

  describe "recompute — derived trip signal" do
    test "suspends only after N transport failures; a success clears it", %{connection: dest} do
      with_window(2, fn ->
        s1 = create_subscription!(dest, "widget.updated")
        ev = create_event!(s1, state: :scheduled)

        record_failure!(ev, "transport")
        Health.recompute()
        refute reload(dest).suspended, "1 failure < N=2 must not trip"

        # A failed row is `:failed`; the scheduler re-promotes it to `:scheduled` before
        # the next attempt, so mirror that (schedule → fail) to log the 2nd failure.
        schedule!(reload(ev))
        record_failure!(reload(ev), "transport")
        Health.recompute()
        assert reload(dest).suspended, "2 failures >= N=2 trips"
        refute reload(s1).suspended

        # A logged success is what clears it on the next recompute.
        schedule!(reload(ev))
        deliver!(reload(ev))
        Health.recompute()
        refute reload(dest).suspended
      end)
    end

    test "a response rejection scopes to the subscription, not the connection",
         %{connection: dest} do
      with_window(1, fn ->
        s1 = create_subscription!(dest, "widget.updated")
        record_failure!(create_event!(s1, state: :scheduled), "response")

        Health.recompute()

        assert reload(s1).suspended
        refute reload(dest).suspended
        assert [%{status: :failed, failure_class: :response}] = logs()
      end)
    end

    test "an unclassified failure defaults to the subscription (narrower blast radius)",
         %{connection: dest} do
      with_window(1, fn ->
        s1 = create_subscription!(dest, "widget.updated")
        record_failure!(create_event!(s1, state: :scheduled), nil)

        Health.recompute()

        assert reload(s1).suspended
        refute reload(dest).suspended
      end)
    end

    test "recompute is transition-only — a re-run does not re-stamp suspended_at",
         %{connection: dest} do
      with_window(1, fn ->
        s1 = create_subscription!(dest, "widget.updated")
        record_failure!(create_event!(s1, state: :scheduled), "transport")

        Health.recompute()
        first = reload(dest).suspended_at
        assert first

        Health.recompute()
        assert reload(dest).suspended_at == first
      end)
    end

    test "a :probe-class failure is logged but ignored by recompute", %{connection: dest} do
      with_window(1, fn ->
        s1 = create_subscription!(dest, "widget.updated")
        ev = create_event!(s1, state: :scheduled)

        # The suspended-failure path: writes a Log row forced to `failure_class: :probe`
        # and records the delivery `:failed` (no backoff — probe-paced). The underlying
        # error is a transport one, but the forced `:probe` class wins.
        record_suspended_failure!(ev)

        assert [log] = logs()
        assert log.status == :failed
        assert log.failure_class == :probe
        assert reload(ev).state == :failed

        # window = 1, yet a `:probe` failure is outside both health windows, so it does
        # NOT trip suspension (a `:transport` failure on its own would).
        Health.recompute()
        refute reload(dest).suspended
        refute reload(s1).suspended
      end)
    end

    test "recompute never unwinds a MANUAL suspension, even with a success in the window",
         %{connection: dest} do
      with_window(1, fn ->
        s1 = create_subscription!(dest, "widget.updated")

        # A prior healthy delivery leaves a `:success` in the connection's window…
        deliver!(create_event!(s1, state: :scheduled))
        # …then an operator manually pauses the (healthy) connection for maintenance.
        manual_suspend!(dest)
        assert reload(dest).suspended
        assert reload(dest).suspension_source == :manual

        # Without a suspension-origin marker the recompute would silently resume it
        # (its frozen window is full of successes). The `:auto`-only guard forbids it.
        Health.recompute()
        assert reload(dest).suspended, "a manual suspension must never be auto-resumed"
      end)
    end

    test "recompute never unwinds a PARKED (opt-in) suspension, even with a success in the window",
         %{connection: dest} do
      with_window(1, fn ->
        s1 = create_subscription!(dest, "widget.updated")

        # The subscription delivered fine before its transform broke — a `:success`
        # sits in its response window — then the parked-backlog opt-in suspends it.
        deliver!(create_event!(s1, state: :scheduled))
        parked_suspend!(s1)
        assert reload(s1).suspended
        assert reload(s1).suspension_source == :parked

        # Parked deliveries write no Log rows, so the window's success would otherwise
        # make recompute unwind the parked-suspend on the next tick (the flap the
        # design forbids — the parked-suspend is a DISTINCT suspension).
        Health.recompute()
        assert reload(s1).suspended, "an opt-in parked-suspend must never be auto-resumed"
      end)
    end

    test "recompute still unwinds a legacy NULL-source suspension (upgrade path)",
         %{connection: dest} do
      with_window(1, fn ->
        s1 = create_subscription!(dest, "widget.updated")

        # A prior healthy delivery leaves a `:success` in the connection's window.
        deliver!(create_event!(s1, state: :scheduled))

        # Simulate a suspension that predates the `suspension_source` column — the
        # state of every in-flight suspension on upgrade day: suspended, source NULL.
        force_suspended_null_source!(dest)
        assert reload(dest).suspended
        assert is_nil(reload(dest).suspension_source)

        # NULL counts as `:auto`, so recompute (seeing the success) still unwinds it —
        # preserving the pre-upgrade recovery guarantee (recompute used to unwind all).
        Health.recompute()
        refute reload(dest).suspended, "a legacy NULL-source suspension must still auto-unsuspend"
      end)
    end
  end

  describe "suspension leaves waiting heads for the probe (no park drain)" do
    test "on suspend the scheduler stops promoting — a waiting head is NOT drained to :pending",
         %{connection: dest} do
      # Park is retired: nothing rewrites a suspended entity's rows. A failed (waiting)
      # head stays `:failed`, and the normal sweep simply skips a suspended entity — so
      # neither the failed head nor a fresh backlog row is promoted while suspended.
      with_window(1, fn ->
        s1 = create_subscription!(dest, "widget.updated")
        failed = create_event!(s1, event_key: "a", state: :scheduled)
        record_failure!(failed, "transport")
        pending = create_event!(s1, event_key: "b", state: :pending)

        Health.recompute()
        assert reload(dest).suspended

        Scheduler.sweep()
        assert reload(failed).state == :failed, "waiting head left `:failed` (no park drain)"
        assert reload(pending).state == :pending, "scheduler promotes nothing while suspended"
      end)
    end

    test "a terminal (:permanent) head is never probed; the probe recovers via a healthy lane",
         %{connection: dest} do
      # Regression guard: a terminal head must never become a probe target — that would
      # loop a known-dead head forever and starve the healthy lane. A terminal `:failed`
      # head blocks its lane (never schedulable), so the probe recovers via a healthy one.
      with_window(1, fn ->
        s1 = create_subscription!(dest, "widget.updated")

        # Terminal lane (created first → oldest event_id) and a separate healthy lane.
        terminal = create_event!(s1, event_key: "terminal", state: :scheduled)
        record_failure!(terminal, "transport")
        stamp_terminal!(terminal, :permanent)
        healthy = create_event!(s1, event_key: "healthy", state: :pending)

        Health.recompute()
        assert reload(dest).suspended
        assert reload(terminal).state == :failed, "terminal head stays `:failed`, lane blocked"

        # The probe skips the terminal lane and promotes the healthy head.
        Health.probe()
        assert reload(healthy).state == :scheduled, "probe recovers via the healthy lane"
        assert reload(terminal).terminal_reason == :permanent, "terminal head untouched"

        # A success on the probed (healthy) head clears the suspension.
        deliver!(reload(healthy))
        Health.recompute()
        refute reload(dest).suspended
      end)
    end
  end

  describe "bounded probe (§7)" do
    test "promotes one schedulable head for a suspended connection; a success recovers it",
         %{connection: dest} do
      with_window(1, fn ->
        s1 = create_subscription!(dest, "widget.updated")
        ev = create_event!(s1, event_key: "p1", state: :scheduled)

        record_failure!(ev, "transport")
        Health.recompute()
        assert reload(dest).suspended
        assert reload(ev).state == :failed, "waiting head is `:failed` (no park drain)"

        Health.probe()
        assert reload(ev).state == :scheduled, "probe promoted the waiting head"

        deliver!(reload(ev))
        Health.recompute()
        refute reload(dest).suspended, "observed success clears suspension"
      end)
    end

    test "probe load is bounded by probe_batch across the suspended set", %{connection: dest} do
      with_health([window_attempts: 1, probe_batch: 1], fn ->
        other = create_connection!(create_user!())

        d1 = create_event!(create_subscription!(dest, "widget.updated"), state: :scheduled)
        record_failure!(d1, "transport")
        Health.recompute()

        d2 = create_event!(create_subscription!(other, "widget.updated"), state: :scheduled)
        record_failure!(d2, "transport")
        Health.recompute()

        assert reload(dest).suspended and reload(other).suspended

        Health.probe()

        scheduled = Enum.count([reload(d1), reload(d2)], &(&1.state == :scheduled))
        assert scheduled == 1, "probe_batch=1 promotes exactly one across the suspended set"
      end)
    end

    test "a probe never jumps a parked head (inherits the scheduler's gates)",
         %{connection: dest} do
      with_window(1, fn ->
        s1 = create_subscription!(dest, "widget.updated")

        # Trip + suspend the connection, then remove that lane so the ONLY remaining
        # work sits behind a parked head.
        trip = create_event!(s1, event_key: "trip", state: :scheduled)
        record_failure!(trip, "transport")
        Health.recompute()
        assert reload(dest).suspended
        cancel!(reload(trip))

        # Lane "p1": a parked head with a younger deliverable behind it.
        parked = create_event!(s1, event_key: "p1", state: :parked, delivery: nil)
        younger = create_event!(s1, event_key: "p1", state: :pending)

        Health.probe()

        assert reload(younger).state == :pending, "must not promote past the parked head"
        assert reload(parked).state == :parked
      end)
    end

    test "a connection probe skips a response-suspended subscription's lane",
         %{connection: dest} do
      with_window(1, fn ->
        s1 = create_subscription!(dest, "widget.updated")

        trip = create_event!(s1, event_key: "trip", state: :scheduled)
        record_failure!(trip, "transport")
        Health.recompute()
        suspend!(s1)
        assert reload(dest).suspended and reload(s1).suspended
        cancel!(reload(trip))

        pending = create_event!(s1, event_key: "p1", state: :pending)

        Health.probe()

        assert reload(pending).state == :pending,
               "the connection probe must not promote a response-suspended subscription's row"
      end)
    end

    test "a probe respects the high-water gate — no jump past an undispatched older event",
         %{connection: dest} do
      with_window(1, fn ->
        s1 = create_subscription!(dest, "widget.updated")

        trip = create_event!(s1, event_key: "trip", state: :scheduled)
        record_failure!(trip, "transport")
        Health.recompute()
        assert reload(dest).suspended
        cancel!(reload(trip))

        # An OLDER same-key Event still in the outbox (dispatched_at IS NULL), then a
        # newer event whose delivery materialised on the same lane. The high-water
        # gate holds the newer behind the older until the older dispatches.
        older = seed_undispatched_event!(event_type: "widget.updated", event_key: "p1")
        newer = create_event!(s1, event_key: "p1")

        Health.probe()

        assert reload(newer).state == :pending,
               "must not promote past the undispatched older event"

        # Once the older event dispatches, the gate clears and the probe promotes it.
        mark_dispatched!(older)
        Health.probe()
        assert reload(newer).state == :scheduled
      end)
    end
  end

  describe "probe rotation & anchor survival (lifecycle regressions)" do
    test "a failing probe advances the cursor so every suspended entity is probed (no starvation)" do
      # More suspended connections than `probe_batch`, all failing fast. A failed probe
      # is logged `failure_class: :probe` — which used to match neither the success nor
      # the scope-class cursor filter, so the SAME batch was re-probed every tick and
      # the rest were NEVER probed. The cursor must now advance on a failing probe.
      with_health([window_attempts: 1, probe_batch: 1], fn ->
        entities =
          for _ <- 1..3 do
            conn = create_connection!(create_user!())
            ev = create_event!(create_subscription!(conn, "widget.updated"), state: :scheduled)
            record_failure!(ev, "transport")
            Health.recompute()
            assert reload(conn).suspended
            %{conn: conn, ev: ev}
          end

        # Three probe ticks, one entity each (probe_batch=1). After each, fail the
        # promoted head (writes a `:probe` Log, returns it to `:failed`) so the next
        # tick must rotate to a different entity.
        probed =
          for _ <- 1..3 do
            Health.probe()

            scheduled = Enum.filter(entities, &(reload(&1.ev).state == :scheduled))
            assert [%{conn: conn, ev: ev}] = scheduled, "exactly one entity probed per tick"

            record_suspended_failure!(reload(ev))
            conn.id
          end

        assert Enum.sort(probed) == Enum.sort(Enum.map(entities, & &1.conn.id)),
               "each failing probe must rotate to a fresh entity — all three probed"
      end)
    end

    test "a suspended entity whose Log anchor was reaped is still probeable (no anchor required)",
         %{connection: dest} do
      with_window(1, fn ->
        s1 = create_subscription!(dest, "widget.updated")
        ev = create_event!(s1, state: :scheduled)
        record_failure!(ev, "transport")
        Health.recompute()
        assert reload(dest).suspended
        assert reload(ev).state == :failed

        # Simulate retention reaping ALL of the connection's Log rows (it deletes every
        # row past `delivery_days` with no status filter), so the entity loses its
        # last probe/recompute anchor. An inner-join probe would drop it here — stuck
        # suspended forever with zero signal.
        delete_all_logs!()
        assert logs() == []

        # The LEFT-join probe keeps the anchorless entity (ordered first, most-starved)
        # and promotes its waiting head so recovery can still be observed.
        Health.probe()

        assert reload(ev).state == :scheduled,
               "an anchorless suspended entity must still be probed"
      end)
    end

    test "the probe skips :manual suspensions, so head-less ones can't starve :auto probing" do
      # The LEFT JOIN's NULLS-FIRST ordering would pin anchorless, unpromotable entities
      # (a manual pause of a quiet connection; a parked-suspended subscription) to the
      # front of the rotation forever — re-creating bug 1's starvation through a
      # different door. Restricting the probe to `:auto` keeps them out entirely, so a
      # genuinely-recovering `:auto` entity is still probed (and no real probe traffic
      # is pushed through an operator-paused endpoint).
      with_health([window_attempts: 1, probe_batch: 1], fn ->
        # Two manually-suspended, head-less connections — anchorless (NULL cursor), so
        # under `NULLS FIRST` they would sit ahead of any anchored `:auto` entity.
        for _ <- 1..2 do
          c = create_connection!(create_user!())
          manual_suspend!(c)
          assert reload(c).suspended and reload(c).suspension_source == :manual
        end

        # One `:auto`-suspended connection with a waiting head.
        auto = create_connection!(create_user!())
        ev = create_event!(create_subscription!(auto, "widget.updated"), state: :scheduled)
        record_failure!(ev, "transport")
        Health.recompute()
        assert reload(auto).suspended and reload(auto).suspension_source == :auto

        # probe_batch=1: without the `:auto` filter a NULL-anchor manual entity wins the
        # single slot and promotes nothing (`:none`), and the `:auto` head is starved.
        Health.probe()
        assert reload(ev).state == :scheduled, "the :auto entity's head must still be probed"
      end)
    end
  end

  describe "probe lane rotation (Log cursor)" do
    test "rotates to a less-recently-probed lane instead of the entity's strict oldest",
         %{connection: dest} do
      with_window(1, fn ->
        s1 = create_subscription!(dest, "widget.updated")

        # Two lanes for the one suspended subscription. L1 ("a") is the OLDER head and
        # the starvation trigger: a head that deterministically fails on every probe
        # (e.g. a per-payload 4xx) and resets back to :pending — so without rotation it
        # is the oldest schedulable head every pass and is re-selected forever.
        l1 = create_event!(s1, event_key: "a", state: :pending)
        l2 = create_event!(s1, event_key: "b", state: :pending)

        suspend!(s1)

        # L1 has already been probed (its deterministic response failure logged); L2
        # never has. The Log id is the lane cursor `rotate_lanes/2` reads.
        log_attempt!(s1, "a", :failed, :response)

        # The probe must rotate to the least-recently-probed lane (L2), NOT re-pick the
        # older, perpetually-failing L1 — otherwise L2 (whose probe could clear the
        # suspension) is starved and the subscription stays suspended forever.
        assert Scheduler.promote_probe(:subscription, s1.id) == :scheduled
        assert reload(l2).state == :scheduled, "probe rotated to the unprobed lane"

        assert reload(l1).state == :pending,
               "the recently-probed oldest lane is skipped this pass"
      end)
    end

    test "with no prior probes, falls back to the strict-oldest lane (event_id tiebreak)",
         %{connection: dest} do
      with_window(1, fn ->
        s1 = create_subscription!(dest, "widget.updated")
        l1 = create_event!(s1, event_key: "a", state: :pending)
        l2 = create_event!(s1, event_key: "b", state: :pending)
        suspend!(s1)

        # No lane has a Log row → the cursors tie on NULL, broken by event_id: the
        # oldest wins, exactly the pre-fix behaviour on the first pass.
        assert Scheduler.promote_probe(:subscription, s1.id) == :scheduled
        assert reload(l1).state == :scheduled, "oldest lane probed first when none probed yet"
        assert reload(l2).state == :pending
      end)
    end

    test "the cursor is scoped per lane — a probe on one lane doesn't reorder the others",
         %{connection: dest} do
      with_window(1, fn ->
        s1 = create_subscription!(dest, "widget.updated")
        # Three lanes, oldest→newest: a, b, c. "a" was probed most recently, "b" earlier.
        la = create_event!(s1, event_key: "a", state: :pending)
        lb = create_event!(s1, event_key: "b", state: :pending)
        lc = create_event!(s1, event_key: "c", state: :pending)
        suspend!(s1)

        log_attempt!(s1, "b", :failed, :response)
        log_attempt!(s1, "a", :failed, :response)

        # "c" has no cursor (NULLS FIRST) → it is probed before either already-probed lane.
        assert Scheduler.promote_probe(:subscription, s1.id) == :scheduled
        assert reload(lc).state == :scheduled
        assert reload(la).state == :pending
        assert reload(lb).state == :pending
      end)
    end
  end

  describe "start_link config threading" do
    test "start_link threads window_attempts through, not just the intervals" do
      # Previously init merged the opts but kept only the intervals; `window_attempts`
      # / `probe_batch` were re-read from app env, so start_link opts were dropped.
      start_supervised!({Health, window_attempts: 7})

      on_exit(fn ->
        :persistent_term.erase({Health, :window_attempts})
        :persistent_term.erase({Health, :probe_batch})
      end)

      assert Health.window_attempts() == 7
    end
  end

  # ── Helpers ───────────────────────────────────────────────────────────────

  defp manual_suspend!(record) do
    Ash.update!(Ash.Changeset.for_update(record, :suspend, %{}, authorize?: false),
      authorize?: false
    )
  end

  defp parked_suspend!(record) do
    Ash.update!(
      Ash.Changeset.for_update(record, :suspend, %{reason: "parked", source: :parked},
        authorize?: false
      ),
      authorize?: false
    )
  end

  defp delete_all_logs!, do: Example.Repo.delete_all("outbound_delivery_logs")

  # Force a connection into a suspension that predates the `suspension_source` column
  # (suspended, source NULL) — the upgrade-day state the recompute must still unwind.
  defp force_suspended_null_source!(connection) do
    Example.Repo.update_all(
      from(c in "outbound_connections", where: c.id == type(^connection.id, Ecto.UUID)),
      set: [suspended: true, suspended_at: DateTime.utc_now(), suspension_source: nil]
    )
  end

  defp cancel!(event) do
    Ash.update!(Ash.Changeset.for_update(event, :cancel, %{}, authorize?: false),
      authorize?: false
    )
  end

  defp suspend!(record) do
    Ash.update!(Ash.Changeset.for_update(record, :suspend, %{}, authorize?: false),
      authorize?: false
    )
  end

  # An Event with no delivery and no `dispatched_at` — still in the outbox, for the
  # high-water gate. Seed it BEFORE the newer event so its UUIDv7 id is older.
  defp seed_undispatched_event!(opts) do
    AshIntegration.event_resource()
    |> Ash.Changeset.for_create(
      :create,
      %{
        event_type: Keyword.fetch!(opts, :event_type),
        version: Keyword.get(opts, :version, 1),
        event_key: Keyword.fetch!(opts, :event_key),
        source_resource: "widget",
        source_resource_id: "r1",
        source_action: "update",
        data: %{}
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false)
  end

  defp mark_dispatched!(event) do
    Ash.update!(
      Ash.Changeset.for_update(event, :mark_dispatched, %{dispatched_at: DateTime.utc_now()},
        authorize?: false
      ),
      authorize?: false
    )
  end

  defp with_window(n, fun), do: with_health([window_attempts: n], fun)

  defp with_health(opts, fun) do
    prev = Application.get_env(:ash_integration, :health)
    Application.put_env(:ash_integration, :health, opts)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ash_integration, :health, prev),
        else: Application.delete_env(:ash_integration, :health)
    end)

    fun.()
  end

  defp record_failure!(event, failure_class) do
    metadata = if failure_class, do: %{"failure_class" => failure_class}, else: %{}

    Ash.update!(
      Ash.Changeset.for_update(
        event,
        :record_failure,
        %{last_error: "boom", delivery_metadata: metadata},
        authorize?: false
      ),
      authorize?: false
    )
  end

  defp schedule!(event) do
    Ash.update!(Ash.Changeset.for_update(event, :schedule, %{}, authorize?: false),
      authorize?: false
    )
  end

  defp record_suspended_failure!(event) do
    Ash.update!(
      Ash.Changeset.for_update(
        event,
        :record_failure,
        %{
          last_error: "boom",
          delivery_metadata: %{"failure_class" => "transport"},
          log_failure_class: :probe
        },
        authorize?: false
      ),
      authorize?: false
    )
  end

  defp stamp_terminal!(delivery, reason) do
    Example.Repo.update_all(
      from(d in "outbound_event_deliveries", where: d.id == type(^delivery.id, Ecto.UUID)),
      set: [terminal_reason: to_string(reason)]
    )
  end

  defp deliver!(event) do
    Ash.update!(
      Ash.Changeset.for_update(event, :deliver, %{delivery_metadata: %{}}, authorize?: false),
      authorize?: false
    )
  end

  defp create_user! do
    Example.Accounts.User
    |> Ash.Changeset.for_create(
      :create,
      %{email: "t-#{System.unique_integer([:positive])}@x.com"},
      authorize?: false
    )
    |> Ash.Changeset.force_change_attribute(:hashed_password, Bcrypt.hash_pwd_salt("test1234"))
    |> Ash.create!(authorize?: false)
  end

  defp create_connection!(owner) do
    Connection
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "dest-#{System.unique_integer([:positive])}",
        owner_id: owner.id,
        transport_config: %{
          type: :http,
          base_url: "http://localhost:9999/webhook",
          auth: %{type: "none"},
          timeout_ms: 5000
        }
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false)
  end

  defp create_subscription!(dest, event_type) do
    Subscription
    |> Ash.Changeset.for_create(
      :create,
      %{
        connection_id: dest.id,
        event_type: event_type,
        version: 1,
        transform_source: "function transform(event, defaults) return event end"
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false)
  end

  # A delivery-attempt `Log` row on a lane — the cursor `rotate_lanes/2` reads to tell
  # which lane was probed least recently. Mirrors what a real probe attempt persists
  # (event_key + failure_class), without driving the full relay loop.
  defp log_attempt!(sub, event_key, status, failure_class) do
    Log
    |> Ash.Changeset.for_create(
      :create,
      %{
        event_type: sub.event_type,
        version: sub.version,
        event_key: event_key,
        status: status,
        failure_class: failure_class,
        subscription_id: sub.id,
        connection_id: sub.connection_id
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false)
  end

  defp create_event!(subscription, overrides), do: build_delivery!(subscription, overrides)

  defp reload(%resource{id: id}), do: Ash.get!(resource, id, authorize?: false)

  defp logs, do: Log |> Ash.read!(authorize?: false)
end
