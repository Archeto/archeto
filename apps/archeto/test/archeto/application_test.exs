defmodule Archeto.ApplicationTest do
  # Pure: `Archeto.Application.children/1` builds child specs and starts
  # nothing, so no DB / sandbox is involved.
  use ExUnit.Case, async: true

  alias Archeto.Application

  # Resolve any child spec form — a module, a `{module, arg}` tuple, or an
  # already-normalized map — down to its supervisor child id, the same way
  # `Supervisor` does when it builds the tree.
  defp child_id(spec), do: Supervisor.child_spec(spec, []).id

  describe "children/1 boot wiring" do
    # Regression guard for bd-6k8519, which shipped the SAME boot-breaking
    # duplicate-`:Task`-id collision TWICE. The two boot Tasks
    # (reconcile_boot_task, merge_queue_boot_task) are gated behind
    # `MergeQueueSupervisor.auto_start?()`, which is false in `test`. So in the
    # test env the colliding children are never appended to the child list and
    # every test — including any supervision-tree test — passes green. Only a
    # real dev/prod boot crashes with "more than one child specification has
    # the id: Task". It took a manual dev boot to catch the bug both times.
    #
    # Passing `auto_start?: true` forces the gated boot Tasks INTO the resolved
    # child list regardless of env, so a future id collision (or a third bare
    # `{Task, fn}` that defaults to the `:Task` id) is caught here by the green
    # suite instead of by a production outage.
    test "every child id is unique with the gated boot tasks included" do
      children = Application.children(auto_start?: true)
      ids = Enum.map(children, &child_id/1)

      assert ids == Enum.uniq(ids),
             "duplicate child ids in Archeto.Application supervision tree: " <>
               inspect(ids -- Enum.uniq(ids)) <>
               ". Each child spec needs a distinct :id — bare {Task, fn} specs " <>
               "all collapse to the default :Task id and crash the boot."

      # Belt-and-suspenders: `Enum.uniq_by` on the resolved specs must preserve
      # length, the exact invariant the application supervisor enforces at boot.
      assert length(Enum.uniq_by(children, &child_id/1)) == length(children)
    end

    test "the gated boot tasks are present when auto_start? is true" do
      ids = Application.children(auto_start?: true) |> Enum.map(&child_id/1)

      assert :reconcile_boot_task in ids
      assert :merge_queue_boot_task in ids
      assert :pr_patrol_boot_task in ids
    end

    test "the single-instance guard precedes the reconcile task when auto_start? is true" do
      # The reconcile Task reads Archeto.SingleInstance.primary?/0, so the guard
      # must be started (and have acquired/declined the lock in its init) first.
      ids = Application.children(auto_start?: true) |> Enum.map(&child_id/1)

      assert Archeto.SingleInstance in ids

      guard_ix = Enum.find_index(ids, &(&1 == Archeto.SingleInstance))
      reconcile_ix = Enum.find_index(ids, &(&1 == :reconcile_boot_task))

      assert guard_ix < reconcile_ix
    end

    test "the migrator runs after the single-instance guard and before reconcile/merge_queue/pr_patrol" do
      # The migrator reads Archeto.SingleInstance.primary?/0 (so the guard must
      # precede it) and brings the schema to head SYNCHRONOUSLY, so it must run
      # before the reconcile/merge_queue/pr_patrol boot Tasks query the database.
      ids = Application.children(auto_start?: true) |> Enum.map(&child_id/1)

      assert Archeto.Boot.Migrator in ids

      guard_ix = Enum.find_index(ids, &(&1 == Archeto.SingleInstance))
      migrator_ix = Enum.find_index(ids, &(&1 == Archeto.Boot.Migrator))
      reconcile_ix = Enum.find_index(ids, &(&1 == :reconcile_boot_task))
      merge_queue_ix = Enum.find_index(ids, &(&1 == :merge_queue_boot_task))
      pr_patrol_ix = Enum.find_index(ids, &(&1 == :pr_patrol_boot_task))

      assert guard_ix < migrator_ix
      assert migrator_ix < reconcile_ix
      # bd-a14qd1: the graph Conductor and its boot reconcile task are gone.
      refute :conductor_reconcile_boot_task in ids
      assert migrator_ix < merge_queue_ix
      assert migrator_ix < pr_patrol_ix
    end

    test "no Repo-reading child starts before the migrators (bd-2hwm9e)" do
      # v0.2.18 booted Autopilot (and the quota/credential readers) ~5s before
      # the migration adding `competence_matrix`. Only the Repo itself and
      # children that never touch a migrated table may precede the migrators.
      ids = Application.children(auto_start?: true) |> Enum.map(&child_id/1)

      allowed_before = [
        Archeto.Repo,
        # In-memory ETS cache for externally-resolved secrets; never reads the Repo.
        Archeto.SecretRefs.Cache,
        Archeto.Vault,
        DNSCluster,
        Phoenix.PubSub.Supervisor,
        Archeto.TaskSupervisor,
        Archeto.SingleInstance,
        # In-memory token buckets; never reads the Repo (RW3).
        Archeto.Nodes.RateLimit,
        # Only runs podman (bd-3glf2a); before the TaskSupervisor so it outlives the capture
        # tasks whose service containers it removes at shutdown. Never reads the Repo.
        Archeto.Screenshots.Capture.Services.Reaper
      ]

      last_gate_ix =
        [
          Archeto.Boot.Migrator,
          Archeto.Boot.ConfigMigrator,
          Archeto.Boot.ProviderAccounts,
          Archeto.Boot.TicketTransitions
        ]
        |> Enum.map(fn id -> Enum.find_index(ids, &(&1 == id)) end)
        |> Enum.max()

      early = Enum.take(ids, last_gate_ix + 1)

      assert early -- allowed_before ==
               [
                 Archeto.Boot.Migrator,
                 Archeto.Boot.ConfigMigrator,
                 Archeto.Boot.ProviderAccounts,
                 Archeto.Boot.TicketTransitions
               ]

      autopilot_ix = Enum.find_index(ids, &(&1 == Archeto.Board.Autopilot))
      assert last_gate_ix < autopilot_ix
    end

    test "the config migrator runs after the schema migrator and before workspace enumeration" do
      # bd-3pqzsa: workspace config lives in a JSON column, so the retired
      # `rig_paths` -> `repo_paths` rename needs a DATA migration at boot. It
      # must run after the schema is at head, and before any boot Task
      # enumerates workspaces — otherwise patrols/queues come up against repo
      # config that is about to change under them.
      ids = Application.children(auto_start?: true) |> Enum.map(&child_id/1)

      assert Archeto.Boot.ConfigMigrator in ids

      migrator_ix = Enum.find_index(ids, &(&1 == Archeto.Boot.Migrator))
      config_migrator_ix = Enum.find_index(ids, &(&1 == Archeto.Boot.ConfigMigrator))
      merge_queue_ix = Enum.find_index(ids, &(&1 == :merge_queue_boot_task))
      pr_patrol_ix = Enum.find_index(ids, &(&1 == :pr_patrol_boot_task))
      dispatch_queue_ix = Enum.find_index(ids, &(&1 == :dispatch_queue_boot_task))

      assert migrator_ix < config_migrator_ix
      assert config_migrator_ix < merge_queue_ix
      assert config_migrator_ix < pr_patrol_ix
      assert config_migrator_ix < dispatch_queue_ix
    end

    test "provider accounts resolve after the migrators and before any workspace dispatch" do
      # bd-cvvb02: the boot classification reads the migration-backup table
      # (so the schema must be at head) and, on a fresh install, joins every
      # workspace to its default account (so it must precede the boot tasks
      # that reconcile, resume and dispatch work).
      ids = Application.children(auto_start?: true) |> Enum.map(&child_id/1)

      accounts_ix = Enum.find_index(ids, &(&1 == Archeto.Boot.ProviderAccounts))
      config_migrator_ix = Enum.find_index(ids, &(&1 == Archeto.Boot.ConfigMigrator))

      assert accounts_ix
      assert config_migrator_ix < accounts_ix

      for later <- [:reconcile_boot_task, :merge_queue_boot_task, :dispatch_queue_boot_task] do
        assert accounts_ix < Enum.find_index(ids, &(&1 == later))
      end

      refute Archeto.Boot.ProviderAccounts in Application.children(auto_start?: false)
    end

    test "the ticket_transitions backfill runs after the migrators and before the queues" do
      # bd-d8fi92: it replays history into a table the migrator creates, and
      # must finish before anything that could write live rows starts.
      ids = Application.children(auto_start?: true) |> Enum.map(&child_id/1)

      backfill_ix = Enum.find_index(ids, &(&1 == Archeto.Boot.TicketTransitions))
      accounts_ix = Enum.find_index(ids, &(&1 == Archeto.Boot.ProviderAccounts))

      assert backfill_ix
      assert Enum.find_index(ids, &(&1 == Archeto.Boot.Migrator)) < backfill_ix
      assert accounts_ix < backfill_ix

      for later <- [:reconcile_boot_task, :merge_queue_boot_task, :dispatch_queue_boot_task] do
        assert backfill_ix < Enum.find_index(ids, &(&1 == later))
      end

      refute Archeto.Boot.TicketTransitions in Application.children(auto_start?: false)
    end

    test "the gated boot tasks are absent when auto_start? is false (the test-env default)" do
      ids = Application.children(auto_start?: false) |> Enum.map(&child_id/1)

      refute :reconcile_boot_task in ids
      refute :merge_queue_boot_task in ids
      refute :pr_patrol_boot_task in ids
      refute Archeto.SingleInstance in ids
      refute Archeto.Boot.Migrator in ids
      refute Archeto.Boot.ConfigMigrator in ids
      refute Archeto.Boot.Optimize in ids
    end

    test "the boot optimize hook runs after provider accounts and before workspace tasks" do
      ids = Application.children(auto_start?: true) |> Enum.map(&child_id/1)

      assert Archeto.Boot.Optimize in ids
      assert Archeto.Repo.OptimizeSweeper in ids

      accounts_ix = Enum.find_index(ids, &(&1 == Archeto.Boot.ProviderAccounts))
      optimize_ix = Enum.find_index(ids, &(&1 == Archeto.Boot.Optimize))
      reconcile_ix = Enum.find_index(ids, &(&1 == :reconcile_boot_task))

      assert accounts_ix < optimize_ix
      assert optimize_ix < reconcile_ix
    end

    # bd-2wnkoq: the quota staleness alert runs on its own timer, as its own
    # child — not inside CloudProbe, whose silence is what it has to catch.
    test "the quota staleness watch is supervised as its own child, in every env" do
      for auto_start? <- [true, false] do
        ids = Application.children(auto_start?: auto_start?) |> Enum.map(&child_id/1)

        assert Archeto.Quota.StalenessWatch in ids
        assert Archeto.Quota.CloudProbe in ids
      end
    end

    test "the provider budget server is supervised in every env, behind its own temporary supervisor (bd-6c8g4t, bd-1p8cxk)" do
      for auto_start? <- [true, false] do
        ids = Application.children(auto_start?: auto_start?) |> Enum.map(&child_id/1)
        assert Archeto.Quota.ShadowSupervisor in ids
        refute Archeto.Quota.Budget.Server in ids
      end
    end
  end

  # K8S-13 (bd-2qfxlc): in the Postgres flavour the boot recovery and every
  # leader-only child sit behind the lease (`Archeto.Leader`).
  describe "leader_gated/2 (the single-writer fence)" do
    defp gated(flavour, auto_start? \\ true) do
      [auto_start?: auto_start?] |> Application.children() |> Application.leader_gated(flavour)
    end

    defp ids(children), do: Enum.map(children, &child_id/1)

    defp leader_children(top) do
      Enum.find_value(top, fn
        {Archeto.Leader.Supervisor, opts} -> Keyword.fetch!(opts, :children)
        _ -> nil
      end)
    end

    test "the SQLite flavour keeps the flat tree and its pid-file guard" do
      flat = Application.children(auto_start?: true)
      assert gated(:sqlite) == flat
      assert Archeto.SingleInstance in ids(flat)
    end

    test "Postgres: the lease replaces the pid-file guard and nothing leader-only is outside it" do
      top_ids = ids(gated(:postgres))

      assert Archeto.Leader.Supervisor in top_ids
      refute Archeto.SingleInstance in top_ids

      for leader_only <- [
            Archeto.Boot.Migrator,
            :reconcile_boot_task,
            :session_adoption_boot_task,
            :merge_queue_boot_task,
            Archeto.Board.Autopilot,
            Archeto.Worker.Supervisor
          ] do
        refute leader_only in top_ids, "#{inspect(leader_only)} must wait for the lease"
      end
    end

    test "Postgres: the infrastructure and the drain stay outside the fence" do
      top = gated(:postgres)

      for always <- [Archeto.Repo, Archeto.Vault, Archeto.Shutdown, Archeto.TaskSupervisor] do
        assert always in ids(top)
      end

      refute Archeto.Shutdown in ids(leader_children(top))
    end

    test "Postgres: boot recovery and the sweep run inside the subtree, in the flat order" do
      flat_ids = ids(Application.children(auto_start?: true))
      inside = ids(leader_children(gated(:postgres)))

      assert :reconcile_boot_task in inside

      assert Enum.find_index(inside, &(&1 == Archeto.Boot.Migrator)) <
               Enum.find_index(inside, &(&1 == :reconcile_boot_task))

      # Nothing after the guard was dropped or reordered: only the drain moved out.
      after_guard = flat_ids |> Enum.drop_while(&(&1 != Archeto.SingleInstance)) |> tl()
      assert inside == after_guard -- [Archeto.Shutdown]
    end

    test "without boot tasks (the test env) there is no guard to replace" do
      assert gated(:postgres, false) == Application.children(auto_start?: false)
    end
  end
end
