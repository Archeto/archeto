defmodule Archeto.Worker.Profile.Elixir do
  @moduledoc """
  The Elixir/Mix toolchain profile (bd-8pqw6x). The values are the ones
  `Archeto.Worker.Image`, `Archeto.Worker.DepsCache` and
  `Archeto.Worker.Worktree` use; those modules read them from here.
  """

  @behaviour Archeto.Worker.Profile

  # Hex and rebar are installed per run into the scratch HOME; the image carries
  # only Elixir. Both envs, because workers compile in `test` and some in `dev`.
  @deps_seed_script """
  set -e
  mix local.hex --force
  mix local.rebar --force
  mix deps.get
  MIX_ENV=test mix deps.compile
  MIX_ENV=dev mix deps.compile
  """

  @impl true
  def name, do: "elixir"

  @impl true
  def markers, do: ["mix.exs"]

  @impl true
  def pin_files, do: [".tool-versions"]

  @impl true
  def lockfiles, do: ["mix.lock"]

  @impl true
  def artifact_dirs, do: ["deps", "_build"]

  @impl true
  def default_toolchain, do: %{erlang: "29.1.1", elixir: "1.20.4"}

  @impl true
  def deps_seed_script, do: @deps_seed_script
end
