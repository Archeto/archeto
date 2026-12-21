defmodule ArchetoCli.Cmd.McpOperatorSocketTest do
  @moduledoc """
  `arb mcp token mint` against the server's real operator socket, on the host's
  own kernel (bd-xffsix): `SO_PEERCRED` and `/proc` on Linux, `LOCAL_PEERCRED`,
  `LOCAL_PEERPID` and `ps` on macOS. Deliberately not tagged `:linux`, so the
  macOS CI job runs it.

  This VM is both the CLI and the listener, so the real policy would refuse it
  as the server itself. `server_pid: -1` names a "server" that is no ancestor
  of this VM, which makes it the operator. The peer credentials, the server's
  own uid and the ancestry walk are all real.
  """
  # async: false — clears the ARB_* process env.
  use ArchetoCli.CliCase, async: false

  import ExUnit.CaptureLog

  alias ArchetoCli.Cmd.Mcp

  @moduletag :capture_log

  setup do
    saved =
      for k <- ~w(ARB_TOKEN ARB_HOST ARB_SESSION_ID ARB_OPERATOR_SOCKET),
          do: {k, System.get_env(k)}

    Enum.each(saved, fn {k, _} -> System.delete_env(k) end)

    on_exit(fn ->
      Enum.each(saved, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end)

    dir =
      Path.join(
        Archeto.Config.Paths.socket_root(),
        "mint-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  # Starts the real listener and points the CLI at it.
  defp listen!(dir, authorize) do
    path = Path.join(dir, "op.sock")

    # No session pidfiles and no service cgroup: neither belongs to the
    # "server" this test stands up.
    authorize =
      Keyword.merge(
        [server_pid: -1, server_cgroup: nil, session_dir: Path.join(dir, "no-sessions")],
        authorize
      )

    start_supervised!({Archeto.MCP.OperatorSocket, path: path, authorize: authorize, name: nil})
    Process.put(:bd2_operator_socket, path)
  end

  test "the operator mints a coordinator token over the socket", %{dir: dir} do
    listen!(dir, [])

    {out, err, code} = capture(fn -> Mcp.run(~w(token mint --json)) end)

    # On Linux a suite run from inside an Archeto session is (rightly) refused
    # by the session-scope check, which reads this VM's real cgroup.
    if in_session_scope?() do
      assert code == 1
      assert err =~ "inside an Archeto session"
    else
      assert code == 0, err

      assert {:ok, %{tier: :coordinator, operator: true}} =
               out
               |> String.trim()
               |> Jason.decode!()
               |> Map.fetch!("token")
               |> Archeto.MCP.verify()
    end
  end

  test "a peer whose uid is not the server's is refused", %{dir: dir} do
    # The kernel's uid is never negative, so no real peer can match.
    listen!(dir, server_uid: -1)

    {result, log} = with_log(fn -> capture(fn -> Mcp.run(~w(token mint --json)) end) end)
    {out, err, code} = result

    assert code == 1
    assert out == ""
    assert err =~ "belongs to a different Unix user"
    # The pid the kernel reported for the connection is this VM's.
    assert log =~ "refused a token mint from pid #{System.pid()}: foreign_uid"
  end

  defp in_session_scope? do
    case File.read("/proc/self/cgroup") do
      {:ok, cgroups} ->
        cgroups
        |> String.split(["/", "\n"])
        |> Enum.any?(&Archeto.Sessions.Naming.session_unit?/1)

      {:error, _} ->
        false
    end
  end
end
