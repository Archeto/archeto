defmodule Wardmast.LegacyModuleNameTest do
  use ExUnit.Case, async: true

  alias Wardmast.LegacyModuleName

  # The name modules carry in this release. The internals rename (R2) changes it;
  # `LegacyModuleName` derives it from its own namespace, so these tests follow.
  @current Module.split(Wardmast.LegacyModuleName) |> hd()

  describe "rewrites every known earlier or later spelling to the current namespace" do
    for legacy <- ["Arbiter", "Wardmast", "Archeto"] do
      test "#{legacy}.X and Elixir.#{legacy}.X" do
        legacy = unquote(legacy)

        assert LegacyModuleName.normalize("#{legacy}.Workflow.Work") ==
                 "#{@current}.Workflow.Work"

        assert LegacyModuleName.normalize("Elixir.#{legacy}.Mergers.Github") ==
                 "Elixir.#{@current}.Mergers.Github"
      end

      test "#{legacy}Web.X and Elixir.#{legacy}Web.X" do
        legacy = unquote(legacy)

        assert LegacyModuleName.normalize("Elixir.#{legacy}Web.Endpoint") ==
                 "Elixir.#{@current}Web.Endpoint"

        assert LegacyModuleName.normalize("#{legacy}Web.Live.Foo") ==
                 "#{@current}Web.Live.Foo"
      end
    end
  end

  test "leaves foreign names alone" do
    assert LegacyModuleName.normalize("Elixir.MyApp.Arbiter.Thing") ==
             "Elixir.MyApp.Arbiter.Thing"

    assert LegacyModuleName.normalize("Elixir.MyApp.Archeto.Thing") ==
             "Elixir.MyApp.Archeto.Thing"

    assert LegacyModuleName.normalize("ArbiterProFake") == "ArbiterProFake"
    assert LegacyModuleName.normalize("ArchetoProFake") == "ArchetoProFake"
    # rename:keep: a legacy-looking name that is not a namespace
    assert LegacyModuleName.normalize("WardmastProFake") == "WardmastProFake"
  end

  test "passes non-binaries through" do
    assert LegacyModuleName.normalize(nil) == nil
  end

  test "legacy_roots/0 lists the namespaces other than the current one" do
    assert @current in ["Wardmast", "Archeto"]
    refute @current in LegacyModuleName.legacy_roots()
    assert "Arbiter" in LegacyModuleName.legacy_roots()
  end

  describe "a stored workflow_module still loads" do
    for legacy <- ["Arbiter", "Wardmast", "Archeto"] do
      test "written as #{legacy}.Workflow.Example.GreetThenWave" do
        assert {:ok, Wardmast.Workflow.Example.GreetThenWave} =
                 Wardmast.Workflows.Machine.load_workflow_module(
                   "#{unquote(legacy)}.Workflow.Example.GreetThenWave"
                 )
      end
    end
  end
end
