defmodule Archeto.Brand do
  @moduledoc """
  The user-facing names of the product, in one place so a rename cannot miss a
  copy-paste instruction. Lives in `archeto_release_env` because both the web app
  and the `archeto` escript depend on it at runtime.
  """

  @doc "The installed CLI binary (`ato` is its short alias)."
  @spec cli() :: String.t()
  def cli, do: "archeto"
end
