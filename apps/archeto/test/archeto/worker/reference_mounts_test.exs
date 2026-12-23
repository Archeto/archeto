defmodule Archeto.Worker.ReferenceMountsTest do
  @moduledoc """
  bd-6hu632 (A1): resolving a ref to a pinned commit and building the read-only
  copy of its committed files (`docs/design/story-planning-support.md` §2.2–2.4).
  """
  use ExUnit.Case, async: false

  alias Archeto.Test.GitFixture
  alias Archeto.Worker.ReferenceMount
  alias Archeto.Worker.ReferenceMounts

  @lfs "version https://git-lfs.github.com/spec/v1\noid sha256:abc\nsize 12\n"

  setup do
    fx = GitFixture.forge_and_checkout(%{"README.md" => "readme\n"})
    paths = fn "specs" -> fx.checkout end
    Map.put(fx, :repo_path, fn repo -> if repo == "specs", do: paths.(repo) end)
  end

  defp entry(ref, extra \\ %{}),
    do: Map.merge(%{repo: "specs", ref: ref, source: :ticket}, extra)

  # The §2.3 repo: attributes that change what `git archive` / a checkout writes,
  # links, a submodule and an LFS pointer.
  defp tricky_repo!(%{seed: seed}) do
    files = %{
      ".gitattributes" =>
        "secret.txt export-ignore\nversion.txt export-subst\ncrlf.txt eol=crlf\nident.txt ident\n",
      "secret.txt" => "kept\n",
      "version.txt" => "$Format:%H$\n",
      "crlf.txt" => "one\ntwo\n",
      "ident.txt" => "$Id$\n",
      "docs/a.md" => "a\n",
      "big.bin" => @lfs,
      "run.sh" => "#!/bin/sh\n"
    }

    for {path, content} <- files do
      full = Path.join(seed, path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, content)
    end

    File.chmod!(Path.join(seed, "run.sh"), 0o755)
    File.ln_s!("a.md", Path.join(seed, "docs/link-in"))
    File.ln_s!("../../etc/passwd", Path.join(seed, "docs/link-out"))
    GitFixture.git!(seed, ["add", "-A"])

    sub = GitFixture.git!(seed, ["rev-parse", "HEAD"])
    GitFixture.git!(seed, ["update-index", "--add", "--cacheinfo", "160000,#{sub},vendor/sub"])
    GitFixture.git!(seed, ["commit", "-q", "-m", "tricky"])
    GitFixture.git!(seed, ["push", "-q", "origin", "main"])
    %{sha: GitFixture.git!(seed, ["rev-parse", "HEAD"]), sub: sub}
  end

  defp build!(fx, entries, scope \\ "bd-1") do
    {:ok, mounts} = ReferenceMounts.resolve(entries, fx.repo_path)
    {:ok, built} = ReferenceMounts.build(scope, mounts, fx.repo_path)
    built
  end

  defp mode(path), do: Bitwise.band(File.lstat!(path).mode, 0o777)

  describe "the §2.3 table" do
    test "regular files have their committed bytes, mode 0444", fx do
      %{sha: sha} = tricky_repo!(fx)
      [%ReferenceMount{sha: ^sha, mount_path: dir}] = build!(fx, [entry("main")])

      assert File.read!(Path.join(dir, "secret.txt")) == "kept\n"
      assert File.read!(Path.join(dir, "version.txt")) == "$Format:%H$\n"
      assert File.read!(Path.join(dir, "crlf.txt")) == "one\ntwo\n"
      assert File.read!(Path.join(dir, "ident.txt")) == "$Id$\n"
      assert File.read!(Path.join(dir, "big.bin")) == @lfs
      assert File.read!(Path.join(dir, "run.sh")) == "#!/bin/sh\n"

      for file <- ~w(secret.txt run.sh docs/a.md), do: assert(mode(Path.join(dir, file)) == 0o444)
      assert mode(dir) == 0o555
      assert mode(Path.join(dir, "docs")) == 0o555
      refute File.exists?(Path.join(dir, ".git"))
    end

    test "symlinks become text files and submodules empty directories", fx do
      tricky_repo!(fx)
      [%{mount_path: dir}] = build!(fx, [entry("main")])

      assert File.lstat!(Path.join(dir, "docs/link-in")).type == :regular
      assert File.read!(Path.join(dir, "docs/link-in")) == "a.md"
      assert File.read!(Path.join(dir, "docs/link-out")) == "../../etc/passwd"
      assert File.dir?(Path.join(dir, "vendor/sub"))
      assert File.ls!(Path.join(dir, "vendor/sub")) == []
    end

    test "links, submodules and pointers are reported and named in the prompt", fx do
      %{sub: sub} = tricky_repo!(fx)
      [mount] = build!(fx, [entry("main")])

      assert Enum.sort_by(mount.report, & &1["path"]) == [
               %{"kind" => "lfs", "path" => "big.bin"},
               %{
                 "kind" => "symlink",
                 "path" => "docs/link-in",
                 "target" => "a.md",
                 "outside" => false
               },
               %{
                 "kind" => "symlink",
                 "path" => "docs/link-out",
                 "target" => "../../etc/passwd",
                 "outside" => true
               },
               %{"kind" => "submodule", "path" => "vendor/sub", "commit" => sub}
             ]

      prompt = ReferenceMounts.prompt_section([mount])

      assert prompt =~ mount.mount_path
      assert prompt =~ "docs/link-in"
      assert prompt =~ "docs/link-out"
      assert prompt =~ "outside"
      assert prompt =~ "vendor/sub"
      assert prompt =~ "big.bin"
      assert prompt =~ String.slice(mount.sha, 0, 12)
    end

    test "a tree with an unsafe path is refused", fx do
      %{seed: seed} = fx
      blob = GitFixture.git!(seed, ["rev-parse", "HEAD:README.md"])

      for {name, branch} <- [{"..", "dotdot"}, {".git", "dotgit"}, {".GIT", "dotgit2"}] do
        tree = mktree!(seed, "100644 blob #{blob}\t#{name}\n")
        push_tree!(seed, tree, branch)

        assert {:error, {:reference_unsafe_path, "specs", ^name}} =
                 ReferenceMounts.resolve([entry(branch)], fx.repo_path)
      end
    end

    test "two entries for one path are refused", fx do
      %{seed: seed} = fx
      blob = GitFixture.git!(seed, ["rev-parse", "HEAD:README.md"])
      inner = mktree!(seed, "100644 blob #{blob}\tf\n")
      tree = mktree!(seed, "100644 blob #{blob}\td\n040000 tree #{inner}\td\n")
      push_tree!(seed, tree, "twice")

      assert {:error, {:reference_unsafe_path, "specs", _}} =
               ReferenceMounts.resolve([entry("twice")], fx.repo_path)
    end
  end

  defp mktree!(repo, listing) do
    file = Path.join(Path.dirname(repo), "mktree-#{System.unique_integer([:positive])}")
    File.write!(file, listing)

    {out, 0} = System.cmd("sh", ["-c", "git -C \"$1\" mktree < \"$2\"", "sh", repo, file])
    String.trim(out)
  end

  defp push_tree!(seed, tree, branch) do
    commit = GitFixture.git!(seed, ["commit-tree", tree, "-m", branch])
    GitFixture.git!(seed, ["push", "-q", "origin", "#{commit}:refs/heads/#{branch}"])
  end

  describe "resolving refs" do
    test "a branch is fetched, so a commit pushed after the clone is seen", fx do
      sha = GitFixture.commit!(fx.seed, %{"new.md" => "new\n"}, "new")
      GitFixture.git!(fx.seed, ["push", "-q", "origin", "main"])

      for ref <- ["main", "origin/main"] do
        assert {:ok, [%{sha: ^sha, ref: ^ref}]} =
                 ReferenceMounts.resolve([entry(ref)], fx.repo_path)
      end
    end

    test "a tag and a full commit SHA resolve", fx do
      first = GitFixture.git!(fx.seed, ["rev-parse", "HEAD"])
      GitFixture.git!(fx.seed, ["tag", "-a", "v1", "-m", "v1"])
      second = GitFixture.commit!(fx.seed, %{"x" => "x\n"}, "x")
      GitFixture.git!(fx.seed, ["push", "-q", "origin", "main", "v1"])

      assert {:ok, [%{sha: ^first}]} = ReferenceMounts.resolve([entry("v1")], fx.repo_path)

      assert {:ok, [%{sha: ^second}]} =
               ReferenceMounts.resolve([entry(second)], fx.repo_path)
    end

    test "a ref that cannot be fetched is refused; the stale local ref is not used", fx do
      GitFixture.git!(fx.checkout, ["branch", "only-local"])

      assert {:error, {:reference_fetch_failed, "specs", reason}} =
               ReferenceMounts.resolve([entry("only-local")], fx.repo_path)

      assert is_binary(reason)

      GitFixture.git!(fx.checkout, ["remote", "set-url", "origin", "/nonexistent.git"])

      assert {:error, {:reference_fetch_failed, "specs", _}} =
               ReferenceMounts.resolve([entry("main")], fx.repo_path)
    end

    test "a repo without a checkout is refused", fx do
      assert {:error, {:reference_repo_unknown, "ghost"}} =
               ReferenceMounts.resolve(
                 [%{repo: "ghost", ref: "main", source: :ticket}],
                 fx.repo_path
               )
    end

    test "a missing folder is refused", fx do
      assert {:error, {:reference_path_missing, "specs", "plans"}} =
               ReferenceMounts.resolve([entry("main", %{subpath: "plans"})], fx.repo_path)
    end

    test "a subpath mounts only that folder, at the folder's own path", fx do
      GitFixture.commit!(fx.seed, %{"plans/one.md" => "1\n", "other.md" => "o\n"}, "plans")
      GitFixture.git!(fx.seed, ["push", "-q", "origin", "main"])

      [mount] = build!(fx, [entry("main", %{subpath: "plans"})])

      assert String.ends_with?(mount.mount_path, "/0-specs/plans")
      assert File.ls!(mount.mount_path) == ["one.md"]
    end

    test "too large a mount, run or number of mounts is refused before any blob is read", fx do
      GitFixture.commit!(fx.seed, %{"blob" => String.duplicate("x", 100)}, "big")
      GitFixture.git!(fx.seed, ["push", "-q", "origin", "main"])

      assert {:error, {:reference_too_large, "specs", bytes}} =
               ReferenceMounts.resolve([entry("main")], fx.repo_path, max_mount_bytes: 50)

      assert bytes > 100 - 1

      GitFixture.git!(fx.seed, ["push", "-q", "origin", "main:refs/heads/b2"])

      assert {:error, {:reference_too_large, "specs", _}} =
               ReferenceMounts.resolve([entry("main"), entry("b2")], fx.repo_path,
                 max_run_bytes: 150
               )

      many = for i <- 1..17, do: entry("b#{i}")

      assert {:error, {:reference_too_large, "specs", _}} =
               ReferenceMounts.resolve(many, fx.repo_path)
    end

    test "one mount per (repo, ref, subpath); two refs of a repo are two", fx do
      GitFixture.git!(fx.seed, ["push", "-q", "origin", "main:refs/heads/other"])

      assert {:ok, mounts} =
               ReferenceMounts.resolve(
                 [entry("main"), entry("other"), entry("main")],
                 fx.repo_path
               )

      assert Enum.map(mounts, & &1.name) == ["0-specs", "1-specs"]
    end
  end

  describe "the mount directory" do
    test "is under <worktree_root>/_refs/<scope>, with unsafe characters replaced", fx do
      [mount] = build!(fx, [entry("main")], "bd-1#review#impl2")

      assert mount.mount_path ==
               Path.join([fx.worktree_root, "_refs", "bd-1_review_impl2", "0-specs"])
    end

    test "resolving creates nothing on disk", fx do
      assert {:ok, _} = ReferenceMounts.resolve([entry("main")], fx.repo_path)
      refute File.exists?(Path.join(fx.worktree_root, "_refs"))
    end

    test "a rebuild from the recorded refs keeps the commit after the ref moved", fx do
      [first] = build!(fx, [entry("main")])
      refs = ReferenceMounts.refs([first])

      GitFixture.commit!(fx.seed, %{"later.md" => "later\n"}, "later")
      GitFixture.git!(fx.seed, ["push", "-q", "origin", "main"])

      {:ok, again} =
        ReferenceMounts.build("bd-1", ReferenceMounts.from_refs(refs), fx.repo_path)

      assert [%{sha: sha, mount_path: path, report: []}] = again
      assert sha == first.sha
      assert path == first.mount_path
      refute File.exists?(Path.join(path, "later.md"))
    end

    test "build replaces a leftover tree, and remove deletes a read-only one", fx do
      [mount] = build!(fx, [entry("main")])
      scope_dir = Path.dirname(mount.mount_path)
      File.chmod!(mount.mount_path, 0o755)
      File.write!(Path.join(mount.mount_path, "leftover"), "x")

      [mount] = build!(fx, [entry("main")])
      refute File.exists?(Path.join(mount.mount_path, "leftover"))

      assert :ok = ReferenceMounts.remove("bd-1")
      refute File.exists?(scope_dir)
      assert :ok = ReferenceMounts.remove("bd-1")
    end

    test "cannot be written by the same user without chmod", fx do
      [mount] = build!(fx, [entry("main")])

      assert {:error, :eacces} = File.write(Path.join(mount.mount_path, "new"), "x")
      assert {:error, :eacces} = File.write(Path.join(mount.mount_path, "README.md"), "x")
    end
  end

  describe "sweep/2" do
    test "removes old trees of dead owners and keeps young or live ones", fx do
      build!(fx, [entry("main")], "old")
      build!(fx, [entry("main")], "young")
      build!(fx, [entry("main")], "live")
      root = ReferenceMounts.root()

      old = {{2000, 1, 1}, {0, 0, 0}}
      File.touch!(Path.join(root, "old"), old)
      File.touch!(Path.join(root, "live"), old)

      assert ReferenceMounts.sweep(root, min_age_ms: 60_000, live_scopes: ["live"]) ==
               [Path.join(root, "old")]

      assert Enum.sort(File.ls!(root)) == ["live", "young"]
    end
  end

  describe "error_message/1 and refusal kinds" do
    alias Archeto.Worker.Dispatch

    @refusals [
      {{:reference_repo_unknown, "specs"}, :invalid, "specs"},
      {{:reference_fetch_failed, "specs", "couldn't find remote ref x"}, :bad_gateway,
       "couldn't find remote ref x"},
      {{:reference_path_missing, "specs", "docs/x"}, :invalid, "docs/x"},
      {{:reference_unsafe_path, "specs", "a/.git/b"}, :invalid, "a/.git/b"},
      {{:reference_too_large, "specs", 268_435_457}, :invalid, "268435457"},
      {{:reference_too_large, "specs", {:mounts, 17}}, :invalid, "17"},
      {{:ambiguous_reference, "specs", ["bd-a", "bd-b"]}, :conflict, "bd-a, bd-b"},
      {{:reference_remote_unsupported, "node-a"}, :conflict, "node-a"},
      {{:reference_build_failed, "specs", :enospc}, :internal, "enospc"}
    ]

    test "every typed error names what it is about and has a refusal kind" do
      for {reason, kind, detail} <- @refusals do
        message = ReferenceMounts.error_message(reason)
        assert message =~ detail, "#{inspect(reason)}: #{message}"
        assert message =~ "reference"
        assert Dispatch.refusal_kind(reason) == kind, inspect(reason)
      end
    end

    test "a git message never carries a credential" do
      url = "https://x-access-token:ghp_#{String.duplicate("a", 36)}@github.com/o/r"

      refute ReferenceMounts.error_message(
               {:reference_fetch_failed, "specs", "unable to access '#{url}'"}
             ) =~ "ghp_"
    end

    test "any other error is not one of its own" do
      assert ReferenceMounts.error_message(:no_repo_configured) == nil
    end
  end
end
