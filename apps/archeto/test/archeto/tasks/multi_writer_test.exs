defmodule Archeto.Tasks.MultiWriterTest do
  @moduledoc """
  PG-5 (bd-5isz7d): the read-then-write sections of the ticket model, raced for
  real. SQLite serialises writers, so a cycle check or a rank renumber that read
  the table and then wrote it was safe there by accident; on Postgres two
  writers read the same snapshot. Each test here starts two writers at once
  (`Archeto.Test.Unboxed.race/1`, a barrier over two committing connections),
  checks the outcome is one a serial order could produce, and repeats that for
  `@rounds` fresh workspaces so an unserialised section fails reliably.
  """
  use ExUnit.Case, async: false

  # Real concurrent writers on separate, committing connections need Postgres:
  # the SQLite flavour has one writer, and the sandbox serialises every test.
  @moduletag :postgres_flavour

  alias Archeto.Accounts
  alias Archeto.Accounts.ProviderAccount
  alias Archeto.Accounts.ProviderCredential
  alias Archeto.Accounts.ProviderSettings
  alias Archeto.Accounts.WorkspaceProviderAccount
  alias Archeto.Agents.Codex.AuthStore
  alias Archeto.Repo
  alias Archeto.Tasks.Create
  alias Archeto.Tasks.Dependencies
  alias Archeto.Tasks.DependencyGraph
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.Permissions
  alias Archeto.Tasks.Rank
  alias Archeto.Tasks.Workspace
  alias Archeto.Test.Unboxed

  require Ash.Query

  @rounds 15

  setup do
    test_pid = self()
    on_exit(fn -> purge_all(test_pid) end)
    :ok
  end

  # ---- dependency cycle check ------------------------------------------------

  describe "two simultaneous dependency adds" do
    test "the two halves of a cycle: one lands, the other is refused as cyclic" do
      for_rounds(fn ws ->
        [a, b] = issues!(ws, ~w(a b))

        results =
          Unboxed.race([
            fn -> Dependencies.add(a.id, b.id, :depends_on) end,
            fn -> Dependencies.add(b.id, a.id, :depends_on) end
          ])

        assert Enum.count(results, &match?({:ok, _}, &1)) == 1, inspect(results)
        assert Enum.count(results, &match?({:error, {:cyclic, _}}, &1)) == 1, inspect(results)
        assert_acyclic([a, b])
      end)
    end

    test "a three-ticket cycle closed from two sides at once" do
      for_rounds(fn ws ->
        [a, b, c] = issues!(ws, ~w(a b c))
        {:ok, _} = Unboxed.run(fn -> Dependencies.add(a.id, b.id, :depends_on) end)

        # a → b exists; b → c and c → a (as `blocks`) each close a → b → c → a.
        results =
          Unboxed.race([
            fn -> Dependencies.add(b.id, c.id, :depends_on) end,
            fn -> Dependencies.add(a.id, c.id, :blocks) end
          ])

        assert Enum.count(results, &match?({:ok, _}, &1)) == 1, inspect(results)
        assert_acyclic([a, b, c])
      end)
    end

    test "a create's edges race a dependency add that would close a cycle through them" do
      for_rounds(fn ws ->
        [a, b] = issues!(ws, ~w(a b))

        # The new ticket n gets `a blocks n` and `n blocks b`, i.e. b → n → a;
        # `a depends_on b` closes it.
        results =
          Unboxed.race([
            fn ->
              Create.run(%{"title" => "n", "workspace_id" => ws.id},
                force: true,
                deps: [a.id],
                blocks: [b.id]
              )
            end,
            fn -> Dependencies.add(a.id, b.id, :depends_on) end
          ])

        assert Enum.count(results, &match?({:ok, _, _}, &1)) +
                 Enum.count(results, &match?({:ok, %Archeto.Tasks.Dependency{}}, &1)) == 1,
               inspect(results)

        assert_acyclic(workspace_issue_ids(ws))
      end)
    end
  end

  # ---- rank ------------------------------------------------------------------

  describe "two simultaneous rank moves" do
    test "into the same gap: distinct ranks, in an order a serial run produces" do
      for_rounds(fn ws ->
        [a, b, x, y] = issues!(ws, ~w(a b x y))

        race_moves(x, y, a)

        assert_distinct_ranks(ws)
        assert order(ws, [a, b, x, y]) in [~w(a x y b), ~w(a y x b)]
      end)
    end

    test "that both have to renumber the workspace: neither move is lost" do
      for_rounds(fn ws ->
        [a, b, x, y] = issues!(ws, ~w(a b x y))

        # No integer between a and b: "after a" renumbers the whole workspace.
        for {issue, rank} <- [{a, 1}, {b, 2}, {x, 3}, {y, 4}], do: set_rank!(issue, rank)

        race_moves(x, y, a)

        assert_distinct_ranks(ws)
        assert order(ws, [a, b, x, y]) in [~w(a x y b), ~w(a y x b)]
      end)
    end
  end

  describe "two simultaneous creates in one workspace" do
    test "draw distinct ranks" do
      for_rounds(fn ws ->
        results =
          Unboxed.race([
            fn -> Ash.create(Issue, %{title: "p", workspace_id: ws.id}) end,
            fn -> Ash.create(Issue, %{title: "q", workspace_id: ws.id}) end
          ])

        assert Enum.all?(results, &match?({:ok, _}, &1)), inspect(results)
        assert_distinct_ranks(ws)
      end)
    end
  end

  # ---- provider settings -----------------------------------------------------

  describe "two simultaneous provider-settings edits" do
    test "two accounts added to one role at once take distinct positions" do
      for_rounds(fn ws ->
        with_accounts([:claude, :codex], fn accounts ->
          results =
            Unboxed.race(
              for account <- accounts,
                  do: fn -> ProviderSettings.add(ws, :implementer, account.id) end
            )

          assert Enum.all?(results, &match?({:ok, _}, &1)), inspect(results)

          positions =
            Unboxed.run(fn ->
              WorkspaceProviderAccount
              |> Ash.Query.filter(workspace_id == ^ws.id)
              |> Ash.read!()
              |> Enum.map(& &1.implementer_position)
              |> Enum.sort()
            end)

          assert positions == [0, 1]

          # The projection read both links too: the second edit saw the first.
          config = Unboxed.run(fn -> Ash.get!(Workspace, ws.id).config end)
          assert Enum.sort(get_in(config, ["agent", "type"])) == ["claude", "codex"]
        end)
      end)
    end
  end

  # ---- provider accounts -------------------------------------------------------

  describe "two simultaneous credential rotations of one account" do
    test "both land, one after the other: one active credential remains" do
      for_rounds(fn _ws ->
        with_accounts([:claude], fn [account] ->
          results =
            Unboxed.race(
              for n <- 1..2,
                  do: fn ->
                    Accounts.rotate_credential(account.id, %{
                      kind: :oauth_token,
                      env_var: "CLAUDE_CODE_OAUTH_TOKEN",
                      secret: "sk-race-#{n}"
                    })
                  end
            )

          assert Enum.all?(results, &match?({:ok, _}, &1)), inspect(results)
          assert [_one] = active_credentials(account)
        end)
      end)
    end
  end

  # bd-d6gt2i: a ChatGPT login stored in provider_credentials is rotated by compare-and-swap;
  # two writers holding the same expected login must not both win (one refresh token each).
  describe "two simultaneous compare-and-swaps of one stored codex login" do
    test "exactly one wins, the loser is a conflict, one valid token remains" do
      for_rounds(fn _ws ->
        with_accounts([:codex], fn [account] ->
          old = codex_auth("rt-0", "2026-10-01T00:00:00Z")

          candidates = [
            codex_auth("rt-a", "2026-10-02T00:00:00Z"),
            codex_auth("rt-b", "2026-10-03T00:00:00Z")
          ]

          {:ok, _} =
            Unboxed.run(fn ->
              Accounts.rotate_credential(account.id, %{kind: :codex_auth_json, secret: old})
            end)

          results =
            Unboxed.race(
              for new <- candidates,
                  do: fn -> AuthStore.compare_and_swap(account.id, old, new) end
            )

          assert Enum.sort(results) == [:ok, {:error, :conflict}], inspect(results)
          assert [_one] = active_credentials(account)
          assert {:ok, stored} = Unboxed.run(fn -> AuthStore.read(account.id) end)
          assert stored in candidates
        end)
      end)
    end
  end

  describe "two opposite account merges at once" do
    test "one lands and the other is refused: no merge cycle" do
      for_rounds(fn _ws ->
        with_accounts([:claude, :claude], fn [a, b] ->
          results =
            Unboxed.race([
              fn -> Accounts.merge_accounts(a.id, b.id) end,
              fn -> Accounts.merge_accounts(b.id, a.id) end
            ])

          assert Enum.count(results, &match?({:ok, _}, &1)) == 1, inspect(results)

          merged_into =
            Unboxed.run(fn ->
              for account <- [a, b],
                  do: Ash.get!(ProviderAccount, account.id).merged_into_id
            end)

          # Exactly one of the two points at the other; the survivor at nothing.
          assert Enum.count(merged_into, &is_nil/1) == 1, inspect(merged_into)
        end)
      end)
    end
  end

  # ---- ticket permissions --------------------------------------------------------

  describe "a permission grant and a denial on one ticket at once" do
    test "both land: the denied permission is off the ticket, the granted one on it" do
      for_rounds(fn ws ->
        issue =
          Unboxed.run(fn ->
            # `prod_ssh` declared by a coordinator is `requested` (grant_by:
            # operator); `tracker_write` is suggested, not carried.
            {:ok, issue} =
              Ash.create(
                Issue,
                %{title: "perm", workspace_id: ws.id, permissions: ["prod_ssh"]},
                context: %{guardrail_authority: :coordinator, permission_actor: "coordinator:t"}
              )

            {:ok, issue} = Permissions.suggest(issue, "tracker_write", actor: "refine:t")
            issue
          end)

        # Each decision starts from the same copy of the ticket, as two
        # requests that loaded it at once do.
        results =
          Unboxed.race([
            fn ->
              Permissions.grant(issue, "tracker_write", authority: :coordinator, actor: "c")
            end,
            fn -> Permissions.deny(issue, "prod_ssh", authority: :operator, actor: "o") end
          ])

        assert Enum.all?(results, &match?({:ok, _}, &1)), inspect(results)
        assert Unboxed.run(fn -> Ash.get!(Issue, issue.id).permissions end) == ["tracker_write"]
      end)
    end
  end

  # ---- helpers ---------------------------------------------------------------

  # Accounts are not workspace rows: delete them (and, by cascade, their
  # links) when the round ends.
  defp with_accounts(providers, fun) do
    n = System.unique_integer([:positive])

    accounts =
      Unboxed.run(fn ->
        for {provider, i} <- Enum.with_index(providers),
            do:
              Ash.create!(ProviderAccount, %{
                provider: provider,
                slug: "pg5-#{provider}-#{n}-#{i}"
              })
      end)

    try do
      fun.(accounts)
    after
      Unboxed.run(fn ->
        Repo.query!("DELETE FROM provider_accounts WHERE id = ANY($1)", [
          Enum.map(accounts, &Ecto.UUID.dump!(&1.id))
        ])
      end)
    end
  end

  defp codex_auth(refresh, last_refresh) do
    Jason.encode!(%{
      "auth_mode" => "chatgpt",
      "OPENAI_API_KEY" => nil,
      "tokens" => %{
        "id_token" => "id",
        "access_token" => "access-" <> refresh,
        "refresh_token" => refresh,
        "account_id" => "acct"
      },
      "last_refresh" => last_refresh
    })
  end

  defp active_credentials(account) do
    Unboxed.run(fn ->
      ProviderCredential
      |> Ash.Query.filter(provider_account_id == ^account.id and active == true)
      |> Ash.read!()
    end)
  end

  defp for_rounds(fun) do
    for round <- 1..@rounds do
      ws = workspace!(round)

      try do
        fun.(ws)
      after
        Unboxed.purge_workspace!(ws.id)
      end
    end
  end

  defp workspace!(round) do
    n = System.unique_integer([:positive])

    ws =
      Unboxed.run(fn ->
        Ash.create!(Workspace, %{name: "pg5-#{round}-#{n}", prefix: "pgv#{n}"})
      end)

    # A crashed round is still swept up by the `on_exit` below.
    :persistent_term.put({__MODULE__, self(), ws.id}, true)
    ws
  end

  defp purge_all(test_pid) do
    for {{__MODULE__, ^test_pid, ws_id} = key, true} <- :persistent_term.get() do
      Unboxed.purge_workspace!(ws_id)
      :persistent_term.erase(key)
    end
  end

  defp issues!(ws, titles) do
    Unboxed.run(fn ->
      for title <- titles, do: Ash.create!(Issue, %{title: title, workspace_id: ws.id})
    end)
  end

  defp race_moves(x, y, a) do
    results =
      Unboxed.race([
        fn -> Rank.move(x, %{after_id: a.id}) end,
        fn -> Rank.move(y, %{after_id: a.id}) end
      ])

    assert Enum.all?(results, &match?({:ok, _}, &1)), inspect(results)
  end

  defp set_rank!(issue, rank) do
    Unboxed.run(fn ->
      Repo.query!("UPDATE issues SET rank = $1 WHERE id = $2", [rank, issue.id])
    end)
  end

  defp ranked(ws) do
    Unboxed.run(fn ->
      Issue
      |> Ash.Query.filter(workspace_id == ^ws.id)
      |> Ash.Query.sort(rank: :asc, created_at: :asc, id: :asc)
      |> Ash.read!()
    end)
  end

  defp assert_distinct_ranks(ws) do
    ranks = ws |> ranked() |> Enum.map(& &1.rank)
    assert ranks == Enum.uniq(ranks), "tied ranks: #{inspect(ranks)}"
  end

  defp order(ws, issues) do
    title = Map.new(issues, &{&1.id, &1.title})
    ws |> ranked() |> Enum.map(&Map.fetch!(title, &1.id))
  end

  defp workspace_issue_ids(ws), do: ws |> ranked() |> Enum.map(& &1.id)

  defp assert_acyclic(ids) when is_list(ids) do
    ids =
      Enum.map(ids, fn
        %{id: id} -> id
        id -> id
      end)

    edges = Unboxed.run(fn -> DependencyGraph.gating_edges(ids) end)
    assert DependencyGraph.detect_cycle(ids, edges) == :ok, "cycle among #{inspect(edges)}"
  end
end
