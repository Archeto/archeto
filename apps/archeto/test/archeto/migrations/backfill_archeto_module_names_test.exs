defmodule Archeto.Migrations.BackfillArchetoModuleNamesTest do
  @moduledoc """
  R2 (`docs/rename/archeto.md`, phase 2): the migration that rewrites module
  names stored as strings to the Archeto namespace. Its `backfill/3` runs here
  against the suite's own database, so both storage flavours cover it. Readers
  accept every spelling (`Archeto.LegacyModuleName`, R1), so an old row loads
  before the backfill as well as after it, and after a rollback's `down`.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Repo
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.Workspace
  alias Archeto.Workflows.Machine
  alias Archeto.Workflows.MachineState

  @migration "priv/repo/migrations_common/*_backfill_archeto_module_names.exs"
  # The namespaces a stored name may carry from before the internals rename.
  @old "Ward" <> "mast"
  @older "Arbiter"

  setup_all do
    [file] = Path.wildcard(Path.join(File.cwd!(), @migration))
    [{migration, _}] = Code.require_file(file)
    {:ok, migration: migration}
  end

  setup do
    {:ok, ws} = Ash.create(Workspace, %{name: "rename-ws", prefix: "rn"})
    {:ok, issue} = Ash.create(Issue, %{title: "renamed", workspace_id: ws.id})
    {:ok, issue: issue}
  end

  defp machine!(issue, name) do
    Ash.create!(MachineState, %{
      workflow_module: name,
      task_id: issue.id,
      vars: %{},
      current_step: "a",
      status: :idle,
      completed_steps: [],
      state: %{}
    })
  end

  defp stored_module(machine), do: Ash.get!(MachineState, machine.id).workflow_module

  # A ticket whose Watchdog lane and ReviewGate round name modules in `root`.
  defp lanes!(issue, root) do
    lane = %{
      "adapter" => "Elixir.#{root}.Mergers.Github",
      "auto_resume_dispatcher" => "Elixir.#{root}Web.Resumer",
      "repo" => "acme/#{@old}"
    }

    gate = %{
      "branch" => "feature/x",
      "merge_opts" => %{"adapter" => "Elixir.#{root}.Mergers.Gitlab", "interval_ms" => 5}
    }

    issue
    |> Ash.update!(%{merge_watch: lane}, action: :record_merge_watch)
    |> Ash.update!(%{review_gate_state: gate}, action: :record_review_gate)
  end

  defp lanes(issue) do
    issue = Ash.get!(Issue, issue.id)
    {issue.merge_watch, issue.review_gate_state}
  end

  test "rewrites workflow modules, merger adapters and merge overrides to Archeto",
       %{issue: issue, migration: m} do
    old = machine!(issue, "#{@old}.TestWorkflows.Three")
    older = machine!(issue, "#{@older}.TestWorkflows.Three")
    current = machine!(issue, "Archeto.TestWorkflows.Three")
    foreign = machine!(issue, "MyApp.#{@old}.Flow")
    issue = lanes!(issue, @old)

    # Before the backfill the old row already loads (R1's compat reader).
    assert {:ok, Archeto.TestWorkflows.Three} = Machine.load_workflow_module(stored_module(old))

    assert m.backfill(Repo, [@older, @old], "Archeto") ==
             %{workflow_machine_states: 2, issues: 1}

    assert stored_module(old) == "Archeto.TestWorkflows.Three"
    assert stored_module(older) == "Archeto.TestWorkflows.Three"
    assert stored_module(current) == "Archeto.TestWorkflows.Three"
    # Only a leading namespace is ours.
    assert stored_module(foreign) == "MyApp.#{@old}.Flow"

    assert {lane, gate} = lanes(issue)

    assert lane == %{
             "adapter" => "Elixir.Archeto.Mergers.Github",
             "auto_resume_dispatcher" => "Elixir.ArchetoWeb.Resumer",
             "repo" => "acme/#{@old}"
           }

    assert gate == %{
             "branch" => "feature/x",
             "merge_opts" => %{"adapter" => "Elixir.Archeto.Mergers.Gitlab", "interval_ms" => 5}
           }

    assert {:ok, Archeto.TestWorkflows.Three} = Machine.load_workflow_module(stored_module(old))
  end

  test "a second run finds nothing to do", %{issue: issue, migration: m} do
    machine!(issue, "#{@old}.TestWorkflows.Three")
    lanes!(issue, @old)

    assert m.backfill(Repo, [@older, @old], "Archeto") == %{workflow_machine_states: 1, issues: 1}
    assert m.backfill(Repo, [@older, @old], "Archeto") == %{workflow_machine_states: 0, issues: 0}
  end

  test "down writes back the spelling the previous release writes, and it still loads",
       %{issue: issue, migration: m} do
    machine = machine!(issue, "Archeto.TestWorkflows.Three")
    issue = lanes!(issue, "Archeto")

    assert m.backfill(Repo, ["Archeto"], @old) == %{workflow_machine_states: 1, issues: 1}

    assert stored_module(machine) == "#{@old}.TestWorkflows.Three"

    assert {%{"adapter" => adapter}, %{"merge_opts" => %{"adapter" => gate_adapter}}} =
             lanes(issue)

    assert adapter == "Elixir.#{@old}.Mergers.Github"
    assert gate_adapter == "Elixir.#{@old}.Mergers.Gitlab"

    assert {:ok, Archeto.TestWorkflows.Three} =
             Machine.load_workflow_module(stored_module(machine))
  end

  test "rows with no lane, or a lane that names no module, are left alone",
       %{issue: issue, migration: m} do
    Ash.update!(issue, %{merge_watch: %{"repo" => "acme/x"}}, action: :record_merge_watch)

    assert m.backfill(Repo, [@older, @old], "Archeto") == %{workflow_machine_states: 0, issues: 0}
    assert {%{"repo" => "acme/x"}, nil} = lanes(issue)
  end
end
