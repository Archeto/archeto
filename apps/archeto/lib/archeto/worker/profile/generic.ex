defmodule Archeto.Worker.Profile.Generic do
  @moduledoc """
  The profile of a repo with no recognised toolchain (bd-8pqw6x): a no-op. No
  pin files, lockfile, build artifacts, default toolchain or deps seed.
  """

  @behaviour Archeto.Worker.Profile

  @impl true
  def name, do: "generic"

  @impl true
  def markers, do: []

  @impl true
  def pin_files, do: []

  @impl true
  def lockfiles, do: []

  @impl true
  def artifact_dirs, do: []

  @impl true
  def default_toolchain, do: %{}

  @impl true
  def deps_seed_script, do: nil
end
