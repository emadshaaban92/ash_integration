defmodule AshIntegration.Supervisor do
  @moduledoc """
  Top-level supervisor for AshIntegration runtime processes.

  Add this to your application's supervision tree:

      children = [
        # ... your other children ...
        AshIntegration.Supervisor
      ]
  """

  use Supervisor

  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    if AshIntegration.enabled?() do
      # Boot verifier: reject cross-mention event-schema conflicts + missing
      # producer callbacks at startup rather than lazily at first dispatch. One
      # scan of the source_domains.
      AshIntegration.Outbound.Declare.Registry.verify!()

      # Build the derived registry once into :persistent_term so dispatch batches,
      # subscription writes, and LiveView renders read it instead of re-scanning the
      # domains on every call.
      AshIntegration.Outbound.Declare.Registry.warm()

      warn_if_catalog_empty()

      # Boot check: the dispatch/delivery concurrency knobs, the relay producers, the
      # scheduler, health, and retention all share the host repo's connection pool.
      # Warn loudly (never crash) if their total exceeds `pool_size`, so an
      # oversubscription surfaces here rather than as DBConnection queue timeouts that
      # land on the failure paths and stall dispatch/delivery throughput.
      AshIntegration.Outbound.PoolCheck.warn_if_oversubscribed()

      # Boot check: a typo'd `lua_sandbox: [apis: …]` entry, or one whose scope
      # replaces a built-in, would otherwise stay invisible until the first
      # transform ran (and parked, or silently lost the built-in's functions).
      # Warns (never crashes) — refusing the host's boot over a transform-sandbox
      # setting is a heavier failure than the one it prevents.
      AshIntegration.Outbound.Delivery.Transform.Runtime.Lua.warn_about_sandbox_config()

      # Inbound command stage (opt-in): only when the host has wired a
      # CommandExecution resource. Verify the command catalog (uniqueness + handler
      # callbacks — code bugs that raise at boot) and warm the routing map, exactly
      # like the outbound registry.
      if inbound_configured?() do
        AshIntegration.Inbound.Declare.Registry.verify!()
        AshIntegration.Inbound.Declare.Registry.warm()
      end

      children = [
        AshIntegration.Transport.KafkaClientManager,
        # The scheduler (brain): promotes pending → scheduled, owning ordering
        # (lane-head selection, the high-water gate, suspension).
        AshIntegration.Outbound.Delivery.Scheduler,
        # The dispatch stage: owns + validates its config (NimbleOptions) and
        # supervises the Broadway outbox relay that claims undispatched Events and
        # fans them out into EventDelivery rows. The scheduler high-water gate
        # keeps ordering correct, so running one pipeline per node is safe.
        AshIntegration.Outbound.Dispatch.Supervisor,
        # The delivery stage (muscle): owns + validates its config and supervises
        # the Broadway relay that claims `:scheduled` EventDelivery rows and executes
        # them over their transport. Replaces the per-delivery Oban job + the
        # DeliveryGuardian — a lost/crashed claim just lets the soft lease expire and
        # another pass re-claims (idempotent), the same model as the dispatch relay.
        AshIntegration.Outbound.Delivery.Supervisor,
        # Health stage: periodically recomputes derived connection/subscription
        # suspension from the delivery Log (no per-failure write) and runs the bounded
        # recovery probe (promotion delegated to the scheduler). Per-node + idempotent
        # — correctness rests on filtered transition writes, not on a singleton.
        AshIntegration.Outbound.Delivery.Health,
        # Retention stage: an autovacuum-style GenServer that owns + validates its
        # config and trims aged Event / EventDelivery / Log rows in bounded passes.
        AshIntegration.Outbound.Retention,
        # Data-drift check: warn (never crash) about subscriptions whose event
        # type/version left the catalog. Runs once, off the boot path (it touches
        # the DB), and is allowed to finish and stay down.
        Supervisor.child_spec(
          {Task, &AshIntegration.Outbound.Declare.Registry.warn_orphaned_subscriptions/0},
          id: :ash_integration_subscription_boot_check,
          restart: :temporary
        )
      ]

      # The command-execution stage (Broadway relay): claims `:pending`
      # CommandExecution rows and executes them. Only started when the host wired
      # the resource; the relay is the universal crash-recovery sweep across
      # transports.
      children =
        children ++
          if inbound_configured?(), do: [AshIntegration.Inbound.Execute.Supervisor], else: []

      Supervisor.init(children, strategy: :one_for_one)
    else
      :ignore
    end
  end

  # The inbound command stage is opt-in: a host wires it by configuring a
  # `command_execution_resource`. Absent it, no inbound boot checks or relay run.
  defp inbound_configured?, do: AshIntegration.inbound_configured?()

  # The runtime is enabled but no resource declares an `outbound_events` block — so
  # nothing will ever be captured or delivered. Almost always a misconfiguration
  # (forgotten `source_domains`, the extension not attached). Warn loudly; don't
  # crash (a host may legitimately stage the runtime before wiring sources).
  defp warn_if_catalog_empty do
    if AshIntegration.Outbound.Declare.Registry.catalog() == %{} do
      require Logger

      Logger.warning(
        "AshIntegration: the runtime is enabled but the event catalog is EMPTY — no " <>
          "resource declares an `outbound_events` block in `source_domains` " <>
          "(#{inspect(AshIntegration.source_domains())}). No events will be captured " <>
          "or delivered. Check `:source_domains` and that the " <>
          "`AshIntegration.Outbound.Declare.Source` extension is attached."
      )
    end
  end
end
