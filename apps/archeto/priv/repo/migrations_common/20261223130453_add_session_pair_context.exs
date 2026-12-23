defmodule Archeto.Repo.Migrations.AddSessionPairContext do
  @moduledoc """
  bd-3u5jb2: what an epic pair session is drawn around — the story branch, the
  folder, where Done pushes, its reference mounts and the story update rows open
  when it started. Null for every other session.
  """

  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add :pair_context, :map
    end
  end
end
