defmodule Archeto.Worker.ReferenceMountsCodexSandboxTest do
  @moduledoc """
  bd-6hu632: under the `workspace-write` sandbox `codex` runs with in `:auto`
  mode, a reference mount is outside every writable root, so a write fails.

  Opt-in, because it needs the installed `codex` CLI and unprivileged user
  namespaces. It runs `codex sandbox` only: no login and no model call.

      cd apps/archeto && mix test --include live_codex \\
        test/archeto/worker/reference_mounts_codex_sandbox_test.exs
  """
  use ExUnit.Case, async: false

  @moduletag :live_codex
  @moduletag :linux

  setup do
    uniq = "#{System.pid()}-#{System.unique_integer([:positive])}"
    # Not under /tmp: `workspace-write` leaves the temporary directory writable.
    base = Path.join(Archeto.Config.Paths.scratch_root(), "ref-mount-codex-#{uniq}")
    wt = Path.join(base, "wt")
    mount = Path.join(base, "_refs/bd-1/0-specs")
    codex_home = Path.join(base, "codex-home")
    # As a worker's: `TMPDIR` is writable under `workspace-write`, so it is set to
    # a directory of its own rather than inherited.
    tmp = Path.join(base, "tmp")
    Enum.each([wt, mount, codex_home, tmp], &File.mkdir_p!/1)
    file = Path.join(mount, "spec.md")
    File.write!(file, "committed\n")
    on_exit(fn -> File.rm_rf!(base) end)

    %{wt: wt, mount: mount, spec_file: file, codex_home: codex_home, tmp: tmp}
  end

  test "a write into the mount fails while the worktree stays writable", ctx do
    codex = System.find_executable("codex") || flunk("codex is not on PATH")

    script = ~S"""
    echo ok > ok.txt && echo WORKTREE_WRITABLE
    grep -q committed "$M/spec.md" && echo READABLE
    ( echo changed > "$M/spec.md" ) 2>/dev/null || echo WRITE_REFUSED
    ( echo new > "$M/new.md" ) 2>/dev/null || echo CREATE_REFUSED
    exit 0
    """

    {out, status} =
      System.cmd(
        codex,
        ["sandbox", "-c", ~s(sandbox_mode="workspace-write"), "--", "sh", "-c", script],
        cd: ctx.wt,
        env: [{"M", ctx.mount}, {"CODEX_HOME", ctx.codex_home}, {"TMPDIR", ctx.tmp}],
        stderr_to_stdout: true
      )

    assert status == 0, out

    for marker <- ~w(WORKTREE_WRITABLE READABLE WRITE_REFUSED CREATE_REFUSED),
        do: assert(out =~ marker, out)

    assert File.read!(ctx.spec_file) == "committed\n"
  end
end
