defmodule Archeto.Tasks.WorkspaceProfileConfigTest do
  @moduledoc "`worker.repos.<repo>.profile` on the workspace (bd-8pqw6x)."
  use Archeto.DataCase, async: false

  alias Archeto.MCP.{Scope, Tools}
  alias Archeto.Tasks.Workspace
  alias Archeto.Tasks.Workspace.ConfigSchema

  defp create(profile) do
    Ash.create(Workspace, %{
      name: "profile-#{System.unique_integer([:positive])}",
      prefix: "pf",
      config: %{"worker" => %{"repos" => %{"app" => %{"profile" => profile}}}}
    })
  end

  defp error_text({:error, error}), do: Exception.message(error)

  test "a named profile and a custom object are stored as written" do
    custom = %{"extends" => "generic", "lockfiles" => ["go.sum"]}

    for profile <- ["elixir", "generic", custom] do
      assert {:ok, ws} = create(profile)
      assert ws.config["worker"]["repos"]["app"]["profile"] == profile
    end
  end

  test "an unusable profile is refused, naming the key" do
    assert error_text(create("cobol")) =~
             ~s(worker.repos.app.profile must be one of "elixir", "generic")

    assert error_text(create(%{"lockfiles" => []})) =~
             "worker.repos.app.profile.extends must be one of"

    assert error_text(create(%{"extends" => "generic", "nope" => 1})) =~
             "worker.repos.app.profile has unknown key(s) nope"
  end

  test "MCP workspace_config_get reads the whole value and a leaf under it" do
    custom = %{"extends" => "elixir", "artifact_dirs" => ["deps"]}
    {:ok, ws} = create(custom)
    scope = %Scope{tier: :coordinator, workspace_id: ws.id}

    assert {:ok, %{value: ^custom}} =
             Tools.workspace_config_get(scope, %{"key" => "worker.repos.app.profile"})

    assert {:ok, %{value: "elixir"}} =
             Tools.workspace_config_get(scope, %{"key" => "worker.repos.app.profile.extends"})
  end

  test "the schema reference documents the key and lists the registered names" do
    assert ConfigSchema.profile_names() == Archeto.Worker.Profile.names()

    %{text: text, enums: enums} = ConfigSchema.describe()
    assert text =~ "worker.repos.<repo>.profile"
    assert enums.profile_names == Archeto.Worker.Profile.names()
  end
end
