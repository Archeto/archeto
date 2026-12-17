defmodule Archeto.Worker.Image.PublishLedgerTest do
  use ExUnit.Case, async: true

  alias Archeto.Worker.Image.PublishLedger

  @moduletag :tmp_dir

  test "images/1 lists each repo's newest publish with its CLI set, providers and seed", %{
    tmp_dir: tmp
  } do
    opts = [ledger: Path.join(tmp, "ledger.term")]

    facts = %{
      providers: ["claude"],
      clis: [%{name: "claude", version: "2.1.0"}],
      seed: %{status: :pushed, reason: nil}
    }

    PublishLedger.record(
      %{repo: "a", repo_path: "/a"},
      [ref: "r@sha256:old", now: ~U[2026-01-01 00:00:00Z]] ++ opts
    )

    PublishLedger.record(
      %{repo: "a", repo_path: "/a"},
      [ref: "r@sha256:new", image: facts, now: ~U[2026-01-02 00:00:00Z]] ++ opts
    )

    assert [%{repo: "a", ref: "r@sha256:new", providers: ["claude"], seed: %{status: :pushed}}] =
             PublishLedger.images(opts)

    assert PublishLedger.images(ledger: nil) == []
  end

  test "touch: false updates ref and image facts without restarting the 14-day clock", %{
    tmp_dir: tmp
  } do
    opts = [ledger: Path.join(tmp, "ledger.term")]
    t0 = ~U[2026-01-01 00:00:00Z]
    t1 = ~U[2026-01-10 00:00:00Z]

    PublishLedger.record(
      %{repo: "a", repo_path: "/a"},
      [ref: "r@sha256:old", now: t0] ++ opts
    )

    PublishLedger.record(
      %{repo: "a", repo_path: "/a"},
      [
        ref: "r@sha256:new",
        image: %{
          providers: ["claude"],
          clis: [%{name: "claude", version: "2.1.311"}],
          seed: %{status: :pushed}
        },
        now: t1,
        touch: false
      ] ++ opts
    )

    assert PublishLedger.last_ref("a", opts) == "r@sha256:new"
    assert [%{repo: "a", ref: "r@sha256:new", at: ^t0}] = PublishLedger.images(opts)
  end

  describe "pre-rename ledgers (bd-brlxev)" do
    import ExUnit.CaptureLog

    # A ledger written before the rename: a ctx holding an `%Arbiter.Tasks.Workspace{}`.
    # The legacy atom is built by patching a same-length placeholder in the bytes, so it
    # never exists in this VM (as in a freshly booted release).
    defp legacy_ledger(at, root \\ "Arbiter") do
      workspace = %{__struct__: :"Elixir.Zzzzzzz.Tasks.Workspace", id: "ws-1", config: %{}}

      entry = fn repo ->
        %{
          key: {repo, "/" <> repo},
          ctx: %{repo: repo, repo_path: "/" <> repo, workspace: workspace},
          at: at,
          ref: "r@sha256:" <> repo
        }
      end

      %{{"a", "/a"} => entry.("a"), {"b", "/b"} => entry.("b")}
      |> :erlang.term_to_binary()
      |> :binary.replace("Elixir.Zzzzzzz.Tasks.Workspace", "Elixir.#{root}.Tasks.Workspace", [
        :global
      ])
    end

    test "recent/2 and last_ref/2 read entries written with Arbiter.* structs", %{tmp_dir: tmp} do
      file = Path.join(tmp, "ledger.term")
      now = ~U[2026-01-02 00:00:00Z]
      File.write!(file, legacy_ledger(now))
      opts = [ledger: file, now: now]

      assert_raise ArgumentError, fn ->
        :erlang.binary_to_term(File.read!(file), [:safe])
      end

      assert [%{ctx: ctx}, _] = PublishLedger.recent(14, opts)
      assert ctx.workspace_id == "ws-1"
      refute Map.has_key?(ctx, :workspace)
      assert PublishLedger.last_ref("a", opts) == "r@sha256:a"
      assert [%{repo: "a"}, %{repo: "b"}] = PublishLedger.images(opts)
    end

    test "recent/2 reads entries written with Archeto.* structs (a later release's ledger)", %{
      tmp_dir: tmp
    } do
      file = Path.join(tmp, "ledger.term")
      now = ~U[2026-01-02 00:00:00Z]
      File.write!(file, legacy_ledger(now, "Archeto"))
      opts = [ledger: file, now: now]

      assert [%{ctx: ctx}, _] = PublishLedger.recent(14, opts)
      assert ctx.workspace_id == "ws-1"
      assert PublishLedger.last_ref("a", opts) == "r@sha256:a"
    end

    test "an unreadable ledger logs a warning naming the path and keeps the file", %{tmp_dir: tmp} do
      file = Path.join(tmp, "ledger.term")
      File.write!(file, "not a term")

      log =
        capture_log([level: :warning], fn ->
          assert PublishLedger.recent(14, ledger: file) == []
        end)

      assert log =~ file
      assert File.read!(file) == "not a term"
    end

    test "new entries hold no module structs and decode safely", %{tmp_dir: tmp} do
      file = Path.join(tmp, "ledger.term")
      workspace = %Archeto.Tasks.Workspace{id: "ws-9", config: %{"worker" => %{}}}

      PublishLedger.record(
        %{repo: "a", repo_path: "/a", workspace: workspace, plan: %{tag: "t"}},
        ledger: file,
        ref: "r@sha256:x"
      )

      entries = :erlang.binary_to_term(File.read!(file), [:safe])
      [%{ctx: ctx}] = Map.values(entries)
      assert ctx.workspace_id == "ws-9"
      refute Map.has_key?(ctx, :workspace)
      refute contains_struct?(entries)
    end

    defp contains_struct?(%DateTime{}), do: false
    defp contains_struct?(%{__struct__: _}), do: true
    defp contains_struct?(%{} = m), do: m |> Map.values() |> Enum.any?(&contains_struct?/1)
    defp contains_struct?(l) when is_list(l), do: Enum.any?(l, &contains_struct?/1)
    defp contains_struct?(t) when is_tuple(t), do: t |> Tuple.to_list() |> contains_struct?()
    defp contains_struct?(_), do: false
  end

  describe "a ledger an earlier release wrote under its own namespace (R2)" do
    # The namespace before the internals rename. It has 8 letters, so an 8-letter
    # placeholder patched in the bytes keeps every atom's length prefix right.
    @old "Ward" <> "mast"

    defp old_namespace_ledger(at) do
      ctx = %{
        repo: "a",
        repo_path: "/a",
        agent: :"Elixir.Qqqqqqqq.Agents.Claude",
        workspace: %{__struct__: :"Elixir.Qqqqqqqq.Tasks.Workspace", id: "ws-1"}
      }

      %{{"a", "/a"} => %{key: {"a", "/a"}, ctx: ctx, at: at, ref: "r@sha256:a"}}
      |> :erlang.term_to_binary()
      |> :binary.replace("Elixir.Qqqqqqqq.", "Elixir.#{@old}.", [:global])
    end

    test "reads its module atoms back under the current namespace", %{tmp_dir: tmp} do
      file = Path.join(tmp, "ledger.term")
      now = ~U[2026-01-02 00:00:00Z]
      File.write!(file, old_namespace_ledger(now))

      assert [%{ctx: ctx}] = PublishLedger.recent(14, ledger: file, now: now)
      assert ctx.agent == Archeto.Agents.Claude
      assert ctx.workspace_id == "ws-1"
    end

    test "migrate_names/1 rewrites the file once, then finds nothing to do", %{tmp_dir: tmp} do
      file = Path.join(tmp, "ledger.term")
      now = ~U[2026-01-02 00:00:00Z]
      File.write!(file, old_namespace_ledger(now))

      assert PublishLedger.migrate_names(ledger: file) == :migrated

      bin = File.read!(file)
      refute bin =~ "Elixir.#{@old}."
      entries = :erlang.binary_to_term(bin, [:safe])
      assert [%{ctx: %{agent: Archeto.Agents.Claude, workspace_id: "ws-1"}}] = Map.values(entries)
      assert PublishLedger.last_ref("a", ledger: file) == "r@sha256:a"

      assert PublishLedger.migrate_names(ledger: file) == :ok
      assert File.read!(file) == bin
    end

    test "migrate_names/1 is a no-op with no ledger file, or recording off", %{tmp_dir: tmp} do
      assert PublishLedger.migrate_names(ledger: Path.join(tmp, "absent.term")) == :ok
      refute File.exists?(Path.join(tmp, "absent.term"))
      assert PublishLedger.migrate_names(ledger: nil) == :ok
    end

    test "migrate_names/1 leaves an unreadable ledger in place and says so", %{tmp_dir: tmp} do
      file = Path.join(tmp, "ledger.term")
      File.write!(file, "not a term")

      assert PublishLedger.migrate_names(ledger: file) == {:error, :undecodable}
      assert File.read!(file) == "not a term"
    end
  end

  describe "lookup/2 right after a boot" do
    # An entry whose ctx holds an atom this VM has not loaded yet (a module not touched
    # since boot). `binary_to_term(.., [:safe])` refuses it, which read as an empty
    # ledger: "never_published" minutes after a publish (bd-6ikux3).
    defp ledger_with_unloaded_atom(tmp) do
      file = Path.join(tmp, "ledger.term")
      placeholder = :ZZplaceholderatomAAAAAAAAAAAA
      key = {"vstim", "/r"}

      entry = %{
        key: key,
        ctx: %{repo: "vstim", repo_path: "/r", extra: placeholder},
        at: ~U[2026-11-03 09:52:41Z],
        ref: "reg/vstim@sha256:abc"
      }

      real = String.duplicate("q", byte_size(Atom.to_string(placeholder)))

      bin =
        :binary.replace(
          :erlang.term_to_binary(%{key => entry}),
          "ZZplaceholderatomAAAAAAAAAAAA",
          real
        )

      File.write!(file, bin)

      assert_raise ArgumentError, fn -> :erlang.binary_to_term(bin, [:safe]) end
      file
    end

    test "a valid ledger holding a not-yet-loaded atom still yields the ref", %{tmp_dir: tmp} do
      file = ledger_with_unloaded_atom(tmp)
      assert {:ok, "reg/vstim@sha256:abc"} = PublishLedger.lookup("vstim", ledger: file)
      assert "reg/vstim@sha256:abc" == PublishLedger.last_ref("vstim", ledger: file)
    end

    test "an undecodable ledger is reported as unreadable, not never_published", %{tmp_dir: tmp} do
      file = Path.join(tmp, "ledger.term")
      File.write!(file, "not a term")

      assert {:error, {:ledger_unreadable, :undecodable}} =
               PublishLedger.lookup("vstim", ledger: file)
    end

    test "absent, empty-for-repo and ref-less ledgers are told apart", %{tmp_dir: tmp} do
      file = Path.join(tmp, "ledger.term")
      assert :never_published = PublishLedger.lookup("vstim", ledger: file)

      PublishLedger.record(%{repo: "other", repo_path: "/o"}, ledger: file, ref: "x@sha256:1")
      assert :never_published = PublishLedger.lookup("vstim", ledger: file)

      PublishLedger.record(%{repo: "vstim", repo_path: "/r"}, ledger: file)
      assert {:error, :no_ref_recorded} = PublishLedger.lookup("vstim", ledger: file)
    end
  end
end
