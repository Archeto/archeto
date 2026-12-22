defmodule ArchetoCli.Cmd.Doctor.CliInstall do
  @moduledoc """
  `archeto doctor`'s "cli on PATH" check: how the `archeto` the shell runs was
  installed, and whether another copy shadows it or is shadowed by it
  (`ArchetoCli.InstallKind`). Two copies mean updating one (`brew upgrade`,
  say) may change nothing that runs, so that is a `:warn`.
  """

  alias ArchetoCli.Cmd.Doctor.Checks.Result
  alias ArchetoCli.InstallKind

  @name "cli on PATH"
  @package_kinds [:homebrew, :desktop]

  @spec check() :: Result.t()
  def check do
    case InstallKind.path_copies() do
      [] ->
        %Result{name: @name, status: :na, detail: "no `archeto` on PATH"}

      [copy] ->
        %Result{name: @name, status: :ok, detail: InstallKind.label(copy)}

      copies ->
        %Result{
          name: @name,
          status: :warn,
          detail: InstallKind.shadowing_warning(copies),
          hint: hint(copies)
        }
    end
  end

  # A package-managed copy that does not run is the one to uncover; otherwise
  # the copies after the first are the leftovers.
  defp hint([first | rest]) do
    case Enum.find(rest, &(&1.kind in @package_kinds)) do
      %{kind: kind, path: path} when first.kind not in @package_kinds ->
        "remove #{first.path} (and the `ato` / `ward` / `wm` / `arb` beside it) so the " <>
          "#{kind} copy at #{path} runs and its updates take effect"

      _ ->
        "remove #{Enum.map_join(rest, ", ", & &1.path)} so only one `archeto` is installed"
    end
  end
end
