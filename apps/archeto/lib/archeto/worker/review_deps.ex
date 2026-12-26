defmodule Archeto.Worker.ReviewDeps do
  @moduledoc """
  Bring a reviewer checkout's `deps/` up to the head's `mix.lock` (bd-kl2xec).

  The checkout is seeded from trees that can be older than the branch
  (`Worktree.seed_review_checkout/3`), so a package the branch, or a merge, added
  is missing and the reviewer cannot compile. `stale/1` finds that by reading
  files only; `refresh/1` then runs `mix deps.get --check-locked`.

  `mix deps.get` evaluates the branch's `mix.exs`, so it never runs unsandboxed:
  it runs in `Archeto.Worker.OfflineCommand`'s host jail with the network left
  on (read-only source, empty environment, operator home blanked, only `_build`
  and `deps` writable). Without a usable jail nothing is fetched. A lock that is
  already satisfied runs nothing at all. Best-effort: a failure is logged and the
  review goes ahead with the seed it has.

  `config :archeto, :review_deps_runner` (`(request, opts) -> answer`) stands in
  for `OfflineCommand.run/2` in tests.
  """

  alias Archeto.Worker.OfflineCommand

  require Logger

  @command "mix deps.get --check-locked"
  @timeout_s 300

  # Mix writes one lock entry per line. Matched as text: evaluating `mix.lock`,
  # as Mix does, would run the branch's code on the host.
  @entry ~r/^\s*"(\w+)": \{:(?:hex, :"?[\w.]+"?, "([^"]+)"|git, "[^"]+", "([0-9a-f]+)")/m
  @hex_version ~r/\{<<"version">>,\s*<<"([^"]+)">>\}/

  @doc "The dependencies `checkout`'s `mix.lock` names that its `deps/` does not hold."
  @spec stale(String.t()) :: [String.t()]
  def stale(checkout) do
    with true <- File.regular?(Path.join(checkout, "mix.exs")),
         {:ok, lock} <- File.read(Path.join(checkout, "mix.lock")) do
      @entry
      |> Regex.scan(lock)
      |> Enum.reject(&installed?(Path.join(checkout, "deps"), &1))
      |> Enum.map(&Enum.at(&1, 1))
    else
      _ -> []
    end
  end

  defp installed?(deps, [_, app, version]),
    do: capture(Path.join([deps, app, "hex_metadata.config"]), @hex_version) == version

  defp installed?(deps, [_, app, _no_hex_version, rev]),
    do: capture(Path.join([deps, app, ".git", "HEAD"]), ~r/\A(\S+)/) == rev

  defp capture(file, regex) do
    with {:ok, text} <- File.read(file),
         [_, value] <- Regex.run(regex, text) do
      value
    else
      _ -> nil
    end
  end

  @doc "Fetch what `stale/1` reports. Always `:ok`."
  @spec refresh(String.t()) :: :ok
  def refresh(checkout) do
    case stale(checkout) do
      [] -> :ok
      missing -> fetch(checkout, missing)
    end
  end

  defp fetch(checkout, missing) do
    runner = Application.get_env(:archeto, :review_deps_runner, &OfflineCommand.run/2)
    request = %{checkout: checkout, command: @command, timeout_s: @timeout_s, placement: :host}
    what = "#{length(missing)} dep(s) behind mix.lock in #{checkout}: #{summary(missing)}"

    case runner.(request, network: :shared) do
      {:ok, %{exit_status: 0}} ->
        Logger.info("ReviewDeps: fetched #{what}")

      {:ok, %{exit_status: status, output: output}} ->
        Logger.warning(
          "ReviewDeps: `#{@command}` exited #{status} for #{what}\n" <>
            String.slice(output, -2000, 2000)
        )

      {:unavailable, reason} ->
        Logger.warning("ReviewDeps: could not fetch #{what}: #{inspect(reason)}")
    end
  end

  defp summary(missing), do: missing |> Enum.take(10) |> Enum.join(", ")
end
