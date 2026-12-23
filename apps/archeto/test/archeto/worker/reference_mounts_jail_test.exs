defmodule Archeto.Worker.ReferenceMountsJailTest do
  @moduledoc """
  bd-6hu632: a reference mount stays unwritable in the host jail, even when the
  operator's `sandbox.writable_paths` covers the directory it lives in.
  """
  # async: false — `wrap/2` writes the ssh mirror under a global config key.
  use ExUnit.Case, async: false

  alias Archeto.Agents.SecurityPolicy
  alias Archeto.Test.JailProbe
  alias Archeto.Worker.Jail
  alias Archeto.Worker.Sandbox

  @moduletag :linux
  @moduletag :capture_log

  @bwrap_skip JailProbe.skip_reason(Jail.probe())

  setup do
    uniq = "#{System.pid()}-#{System.unique_integer([:positive])}"
    # Not under /tmp: the jail mounts a private tmpfs there.
    base = Path.join(Archeto.Config.Paths.scratch_root(), "ref-mount-jail-#{uniq}")
    wt = Path.join(base, "wt")
    refs = Path.join(base, "_refs")
    mount = Path.join(refs, "bd-1/0-specs")
    File.mkdir_p!(wt)
    File.mkdir_p!(mount)
    file = Path.join(mount, "spec.md")
    # Left writable on disk: only the sandbox stands between a write and the file.
    File.write!(file, "committed\n")

    prev = Application.get_env(:archeto, :worker_jail_ssh_shadow_root)
    Application.put_env(:archeto, :worker_jail_ssh_shadow_root, Path.join(base, "shadow"))

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:archeto, :worker_jail_ssh_shadow_root),
        else: Application.put_env(:archeto, :worker_jail_ssh_shadow_root, prev)

      File.rm_rf!(base)
    end)

    policy = %{SecurityPolicy.base() | reference_paths: [mount]}
    %{wt: wt, refs: refs, mount: mount, spec_file: file, policy: policy}
  end

  defp index_of(argv, sequence) do
    argv
    |> Enum.chunk_every(length(sequence), 1, :discard)
    |> Enum.find_index(&(&1 == sequence))
  end

  test "the mount is bound read-only after every writable bind", ctx do
    assert {:ok, argv} =
             Sandbox.wrap(ctx.policy, ["true"], worktree: ctx.wt, writable_paths: [ctx.refs])

    writable = index_of(argv, ["--bind-try", ctx.refs, ctx.refs])
    readonly = index_of(argv, ["--ro-bind", ctx.mount, ctx.mount])

    assert writable, inspect(argv)
    assert readonly, inspect(argv)
    assert readonly > writable
  end

  # agy's `hide_reads` masks the whole worktree root, which is where `_refs` lives:
  # other runs' mounts disappear, and this run's are bound back on top.
  test "under hide_reads the run's own mount is bound back over the masked root", ctx do
    root = Archeto.Config.Paths.worktree_root()
    scope = Path.join([root, "_refs", "jail-hide-#{System.unique_integer([:positive])}"])
    mount = Path.join(scope, "0-specs")
    File.mkdir_p!(mount)
    on_exit(fn -> File.rm_rf!(scope) end)
    policy = %{ctx.policy | reference_paths: [mount]}

    assert {:ok, argv} =
             Sandbox.wrap(policy, ["true"], worktree: ctx.wt, hide_reads: true, hide_repos: [])

    masked = index_of(argv, ["--tmpfs", root])
    readonly = index_of(argv, ["--ro-bind", mount, mount])

    assert masked, inspect(argv)
    assert readonly, inspect(argv)
    assert readonly > masked
  end

  if @bwrap_skip, do: @tag(skip: @bwrap_skip)
  @tag :bwrap
  test "a write into the mount fails under a real bwrap", ctx do
    script = ~S"""
    grep -q committed "$M/spec.md" && echo READABLE
    ( echo changed > "$M/spec.md" ) 2>/dev/null || echo WRITE_REFUSED
    ( echo new > "$M/new.md" ) 2>/dev/null || echo CREATE_REFUSED
    rm -f "$M/spec.md" 2>/dev/null || echo RM_REFUSED
    ( echo ok > "$R/sibling.txt" ) && echo PARENT_WRITABLE
    exit 0
    """

    assert {:ok, [bwrap | args]} =
             Sandbox.wrap(ctx.policy, ["sh", "-c", script],
               worktree: ctx.wt,
               writable_paths: [ctx.refs]
             )

    {out, status} =
      System.cmd(bwrap, args,
        stderr_to_stdout: true,
        env: [{"M", ctx.mount}, {"R", ctx.refs}]
      )

    JailProbe.evidence("reference mount", out)
    assert status == 0, out

    for marker <- ~w(READABLE WRITE_REFUSED CREATE_REFUSED RM_REFUSED PARENT_WRITABLE),
        do: assert(out =~ marker, out)

    assert File.read!(ctx.spec_file) == "committed\n"
    refute File.exists?(Path.join(ctx.mount, "new.md"))
  end
end
