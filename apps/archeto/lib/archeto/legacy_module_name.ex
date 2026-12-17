defmodule Archeto.LegacyModuleName do
  @moduledoc """
  Reads module names that were persisted under an earlier (or, during the
  Wardmast -> Archeto bridge, a later) product name.

  A few rows store a module name as a string — a workflow machine's
  `workflow_module` (`inspect/1`), a PR lane's merger adapter, a resident
  author's merge overrides (`"Elixir.Arbiter.Mergers.Github"`) — and the
  `Worker.Image.PublishLedger` stores module atoms in its term file. Table and
  column names do not change, and neither does the stored data: instead these
  readers pass the string through `normalize/1` before resolving it, so a row
  written by any release still names a module that exists.

  Three namespaces are recognised: `Arbiter`, `Wardmast` and `Archeto`, each
  with its `Web` twin (`ArbiterWeb.`, ...). Whichever one this module itself
  lives in is the *current* one (`current_root/0`, read off `__MODULE__`, so the
  scripted internals rename flips it with no edit here); a leading name in any
  of the others is rewritten to it. That is what lets a row written by the
  Archeto release be read by a Wardmast one (rollback) and vice versa.

  Writers always emit the current name. R2 backfilled the stored rows (the
  `backfill_archeto_module_names` migration) and the ledger file
  (`Archeto.Worker.Image.PublishLedger.migrate_names/1`); the legacy entries stay
  for rollbacks and old files until the dates in `docs/rename/archeto.md`.
  """

  @roots ["Arbiter", "Wardmast", "Archeto"]

  @doc "The namespace modules carry in this release (`\"Archeto\"` since the internals rename, R2)."
  @spec current_root() :: String.t()
  def current_root, do: __MODULE__ |> Module.split() |> hd()

  @doc "Every other recognised namespace: those a stored name may need rewriting from."
  @spec legacy_roots() :: [String.t()]
  def legacy_roots, do: @roots -- [current_root()]

  @doc """
  Rewrite a leading `Arbiter.` / `Wardmast.` / `Archeto.` (or the `Web` twin,
  optionally `Elixir.`-prefixed) to the current namespace.
  """
  @spec normalize(term()) :: term()
  def normalize(name) when is_binary(name) do
    current = current_root()

    case Regex.named_captures(
           ~r/\A(?<elixir>Elixir\.)?(?<root>Arbiter|Wardmast|Archeto)(?<web>Web)?\./,
           name
         ) do
      %{"root" => ^current} ->
        name

      %{"elixir" => elixir, "root" => root, "web" => web} ->
        String.replace_prefix(name, elixir <> root <> web <> ".", elixir <> current <> web <> ".")

      nil ->
        name
    end
  end

  def normalize(other), do: other
end
