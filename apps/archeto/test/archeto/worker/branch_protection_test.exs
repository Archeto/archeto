defmodule Archeto.Worker.BranchProtectionTest do
  @moduledoc """
  bd-3u5jb2, design §6.3: whether the server may push a story branch. Only
  `:unprotected` lets a push happen; a protected branch and one whose protection
  cannot be read both refuse.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Tasks.Workspace
  alias Archeto.Worker.BranchProtection
  alias Archeto.Worker.HostCredential

  # A minted GitLab token is revoked when the test process exits, by which time
  # the stub is gone; the log of that is noise here.
  @moduletag :capture_log

  @forge __MODULE__.Forge
  @mint Archeto.Worker.GitCredential.HTTP
  @github "https://github.com/acme/widget.git"
  @gitlab "https://gitlab.com/acme/widget.git"
  @ref "story/auth-v2"

  setup do
    HostCredential.Cache.clear()
    :ok
  end

  defp workspace(git_credentials, secrets, merge) do
    config =
      %{"git_credentials" => git_credentials}
      |> then(&if(merge, do: Map.put(&1, "merge", merge), else: &1))

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "bp-#{System.unique_integer([:positive])}",
        prefix: "bp",
        config: config,
        secrets: secrets
      })

    ws
  end

  defp entry(map), do: %{"repos" => %{"widget" => map}}

  defp github_merge(token \\ "merge-token"),
    do: %{"strategy" => "github", "config" => %{"credentials_ref" => token}}

  defp gitlab_merge(token \\ "merge-token"),
    do: %{
      "strategy" => "gitlab",
      "config" => %{"credentials_ref" => token, "host" => "gitlab.com", "project_id" => 1}
    }

  defp rsa_pem do
    key = :public_key.generate_key({:rsa, 2048, 65_537})
    :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])
  end

  # The five credential kinds and `legacy_operator`, with the token each reads
  # the protection with (§6.3's table).
  defp credential_case(:deploy_key, merge) do
    {workspace(entry(%{"kind" => "deploy_key", "key_secret" => "K"}), %{"K" => "key"}, merge),
     "merge-token"}
  end

  defp credential_case(:legacy_operator, merge) do
    {workspace(entry(%{"legacy_operator" => true}), %{}, merge), "merge-token"}
  end

  defp credential_case(:github_app, merge) do
    ws =
      workspace(
        entry(%{
          "kind" => "github_app",
          "app_id" => "42",
          "installation_id" => "7",
          "private_key_secret" => "APP"
        }),
        %{"APP" => rsa_pem()},
        merge
      )

    {ws, "ghs_app"}
  end

  defp credential_case(:token, merge) do
    ws =
      workspace(entry(%{"kind" => "token", "token_secret" => "T"}), %{"T" => "fine-token"}, merge)

    {ws, "fine-token"}
  end

  defp credential_case(:gitlab_project_token, merge) do
    ws =
      workspace(
        entry(%{"kind" => "gitlab_project_token", "parent_token_secret" => "P"}),
        %{"P" => "parent-token"},
        merge
      )

    {ws, "glpat_minted"}
  end

  defp credential_case(:gitlab_bot_token, merge) do
    ws =
      workspace(
        entry(%{
          "kind" => "gitlab_bot_token",
          "secret" => "B",
          "projects" => ["acme/widget"],
          "expires_at" => Date.utc_today() |> Date.add(30) |> Date.to_iso8601()
        }),
        %{"B" => "bot-token"},
        merge
      )

    {ws, "bot-token"}
  end

  # The mint and token-check requests the credential kinds make.
  defp stub_credentials do
    Req.Test.stub(@mint, fn conn ->
      cond do
        String.ends_with?(conn.request_path, "/access_tokens") and
            conn.request_path =~ "installations" ->
          conn
          |> Plug.Conn.put_status(201)
          |> Req.Test.json(%{"token" => "ghs_app", "expires_at" => "2099-01-01T00:00:00Z"})

        conn.method == "POST" and conn.request_path =~ "access_tokens" ->
          conn
          |> Plug.Conn.put_status(201)
          |> Req.Test.json(%{
            "id" => 9,
            "token" => "glpat_minted",
            "scopes" => ["read_api", "write_repository"],
            "access_level" => 30
          })

        conn.request_path =~ "personal_access_tokens" ->
          Req.Test.json(conn, %{
            "scopes" => ["read_api", "read_repository", "write_repository"],
            "expires_at" => Date.utc_today() |> Date.add(30) |> Date.to_iso8601()
          })

        conn.request_path =~ "/projects" ->
          Req.Test.json(conn, [%{"path_with_namespace" => "acme/widget"}])

        conn.request_path == "/user" ->
          Req.Test.json(conn, %{"login" => "bot"})

        true ->
          Req.Test.json(conn, %{})
      end
    end)
  end

  # `responses`: what the forge says for the branch and for its rules.
  defp stub_forge(opts) do
    test_pid = self()
    branch = Keyword.get(opts, :branch, %{"name" => @ref, "protected" => false})
    rules = Keyword.get(opts, :rules, [])
    status = Keyword.get(opts, :status, 200)

    Req.Test.stub(@forge, fn conn ->
      send(
        test_pid,
        {:forge, conn.host, conn.request_path, Plug.Conn.get_req_header(conn, "authorization"),
         Plug.Conn.get_req_header(conn, "private-token")}
      )

      cond do
        status != 200 ->
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"message" => "no"})

        conn.request_path =~ "/rules/branches/" ->
          Req.Test.json(conn, rules)

        true ->
          Req.Test.json(conn, branch)
      end
    end)
  end

  defp check(ws, url, opts \\ []) do
    BranchProtection.check(
      ws,
      "widget",
      @ref,
      Keyword.merge(
        [
          remote_url: url,
          req_options: [plug: {Req.Test, @forge}, retry: false],
          credential_req_options: [plug: {Req.Test, @mint}]
        ],
        opts
      )
    )
  end

  describe "a GitHub repo" do
    for kind <- [:github_app, :token, :deploy_key, :legacy_operator] do
      test "#{kind}: an unprotected branch is pushable, read with that kind's token" do
        stub_credentials()
        stub_forge([])
        {ws, token} = credential_case(unquote(kind), github_merge())

        assert check(ws, @github) == :unprotected

        assert_received {:forge, "api.github.com", "/repos/acme/widget/branches/story/auth-v2",
                         ["Bearer " <> ^token], _}

        assert_received {:forge, _, "/repos/acme/widget/rules/branches/story/auth-v2",
                         ["Bearer " <> ^token], _}
      end

      test "#{kind}: a classic protection rule refuses" do
        stub_credentials()
        stub_forge(branch: %{"name" => @ref, "protected" => true})
        {ws, _} = credential_case(unquote(kind), github_merge())

        assert {:protected, _why} = check(ws, @github)
      end

      test "#{kind}: a ruleset rule refuses" do
        stub_credentials()
        stub_forge(rules: [%{"type" => "deletion"}, %{"type" => "pull_request"}])
        {ws, _} = credential_case(unquote(kind), github_merge())

        assert {:protected, why} = check(ws, @github)
        assert why =~ "pull_request"
      end

      test "#{kind}: a denied request is unknown" do
        stub_credentials()
        stub_forge(status: 403)
        {ws, _} = credential_case(unquote(kind), github_merge())

        assert {:unknown, _why} = check(ws, @github)
      end
    end

    test "creation, deletion and non_fast_forward rules do not restrict an ordinary push" do
      stub_forge(
        rules: [%{"type" => "creation"}, %{"type" => "deletion"}, %{"type" => "non_fast_forward"}]
      )

      {ws, _} = credential_case(:deploy_key, github_merge())
      assert check(ws, @github) == :unprotected
    end

    test "a failed rules request is unknown even when the branch reads unprotected" do
      Req.Test.stub(@forge, fn conn ->
        if conn.request_path =~ "/rules/",
          do: conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{}),
          else: Req.Test.json(conn, %{"name" => @ref, "protected" => false})
      end)

      {ws, _} = credential_case(:deploy_key, github_merge())
      assert {:unknown, _} = check(ws, @github)
    end

    test "an answer about another branch (a renamed one) is unknown" do
      stub_forge(branch: %{"name" => "somewhere-else", "protected" => false})
      {ws, _} = credential_case(:deploy_key, github_merge())
      assert {:unknown, _} = check(ws, @github)
    end

    test "an answer without a protected flag is unknown" do
      stub_forge(branch: %{"name" => @ref})
      {ws, _} = credential_case(:deploy_key, github_merge())
      assert {:unknown, _} = check(ws, @github)
    end

    test "an scp-style ssh remote is read like the https one" do
      stub_forge([])
      {ws, _} = credential_case(:deploy_key, github_merge())
      assert check(ws, "git@github.com:acme/widget.git") == :unprotected
    end
  end

  describe "a GitLab repo" do
    for kind <- [
          :gitlab_project_token,
          :gitlab_bot_token,
          :deploy_key,
          :legacy_operator
        ] do
      test "#{kind}: unprotected, then a wildcard rule reported on the branch refuses" do
        stub_credentials()
        {ws, token} = credential_case(unquote(kind), gitlab_merge())

        stub_forge([])
        assert check(ws, @gitlab) == :unprotected

        assert_received {:forge, "gitlab.com",
                         "/api/v4/projects/acme%2Fwidget/repository/branches/story%2Fauth-v2", _,
                         [^token]}

        # A `story/*` protected-branch rule is what GitLab reports here.
        stub_forge(branch: %{"name" => @ref, "protected" => true})
        assert {:protected, _why} = check(ws, @gitlab)
      end

      test "#{kind}: a denied request is unknown" do
        stub_credentials()
        stub_forge(status: 401)
        {ws, _} = credential_case(unquote(kind), gitlab_merge())

        assert {:unknown, _} = check(ws, @gitlab)
      end
    end

    test "a `token` entry for a gitlab host reads with that token" do
      stub_forge([])

      ws =
        workspace(
          entry(%{"kind" => "token", "token_secret" => "T", "host" => "gitlab.com"}),
          %{"T" => "glpat-fine"},
          gitlab_merge()
        )

      stub_credentials()
      assert check(ws, @gitlab) == :unprotected
      assert_received {:forge, "gitlab.com", _, _, ["glpat-fine"]}

      stub_forge(branch: %{"name" => @ref, "protected" => true})
      assert {:protected, _why} = check(ws, @gitlab)
    end
  end

  describe "what counts as unknown" do
    test "no token: a deploy key with no merger credential" do
      stub_forge([])
      {ws, _} = credential_case(:deploy_key, nil)

      assert {:unknown, why} = check(ws, @github)
      assert why =~ "token"
      refute_received {:forge, _, _, _, _}
    end

    test "no token: the merger is for another forge, so its token is not sent here" do
      stub_forge([])
      {ws, _} = credential_case(:legacy_operator, gitlab_merge())

      assert {:unknown, _} = check(ws, @github)
      refute_received {:forge, _, _, _, _}
    end

    test "no token: the entry is pinned to another host than the remote" do
      stub_forge([])

      ws =
        workspace(
          entry(%{"kind" => "token", "token_secret" => "T", "host" => "github.example.com"}),
          %{"T" => "x"},
          nil
        )

      assert {:unknown, _} = check(ws, @github)
      refute_received {:forge, _, _, _, _}
    end

    test "an unsupported forge" do
      stub_forge([])
      {ws, _} = credential_case(:deploy_key, github_merge())

      assert {:unknown, why} = check(ws, "https://git.example.org/acme/widget.git")
      assert why =~ "git.example.org"
      refute_received {:forge, _, _, _, _}
    end

    test "a remote that is a local path" do
      {ws, _} = credential_case(:deploy_key, github_merge())
      assert {:unknown, _} = check(ws, "/srv/git/widget.git")
    end

    test "a repo nobody configured a credential for" do
      stub_forge([])
      ws = workspace(%{}, %{}, github_merge())

      assert {:unknown, _} = check(ws, @github)
      refute_received {:forge, _, _, _, _}
    end
  end

  describe "a self-hosted forge" do
    test "is reached at the merger's base_url when it is the remote's host" do
      stub_forge([])

      ws =
        workspace(entry(%{"legacy_operator" => true}), %{}, %{
          "strategy" => "gitlab",
          "config" => %{
            "credentials_ref" => "merge-token",
            "host" => "gitlab.internal",
            "project_id" => 1
          }
        })

      assert check(ws, "git@gitlab.internal:acme/widget.git") == :unprotected
      assert_received {:forge, "gitlab.internal", _, _, ["merge-token"]}
    end
  end
end
