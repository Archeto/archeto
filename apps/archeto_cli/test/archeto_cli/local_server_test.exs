defmodule ArchetoCli.LocalServerTest do
  # bd-pc2vz2: with no environment variables, `archeto` finds the server a
  # desktop app started on this machine: its data home and its port. Mutates
  # process env and the app env, so not async.
  use ExUnit.Case, async: false

  alias ArchetoCli.{Client, LocalServer, OperatorSocket, ProcessProbe}
  alias ArchetoCli.Cmd.InstallService.DataHome
  alias ArchetoCli.Cmd.ReleaseDeploy.ReleaseFiles

  @moduletag :tmp_dir

  @vars ~w(ARCHETO_DATA_HOME WARDMAST_DATA_HOME ARB_DATA_HOME ARBITER_DATA_HOME
           ARCHETO_HOST WARDMAST_HOST ARB_HOST ARBITER_HOST
           ARCHETO_PORT WARDMAST_PORT ARB_PORT ARBITER_PORT ARB_OPERATOR_SOCKET ARB_HOME)

  setup %{tmp_dir: tmp} do
    saved = Map.new(@vars, &{&1, System.get_env(&1)})
    saved_dir = Application.fetch_env(:archeto, :data_dir)
    saved_seam = Application.fetch_env(:archeto_cli, :local_server)
    Enum.each(@vars, &System.delete_env/1)
    Application.delete_env(:archeto, :data_dir)

    # A macOS host with a fresh user home and no /run/user.
    Application.put_env(:archeto_cli, :local_server,
      user_home: tmp,
      os: {:unix, :darwin},
      runtime_dir: nil
    )

    on_exit(fn ->
      Enum.each(saved, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)

      restore(:archeto, :data_dir, saved_dir)
      restore(:archeto_cli, :local_server, saved_seam)
    end)

    {:ok,
     desktop: Path.join([tmp, "Library", "Application Support", "Wardmast"]),
     dot: Path.join(tmp, ".archeto")}
  end

  defp restore(app, key, {:ok, v}), do: Application.put_env(app, key, v)
  defp restore(app, key, :error), do: Application.delete_env(app, key)

  # A record naming this test VM: a pid that is certainly alive.
  defp live_record(port) do
    pid = String.to_integer(System.pid())
    %{pid: pid, port: port, version: "0.6.74", start_time: ProcessProbe.start_time(pid)}
  end

  defp record!(home, record) do
    File.mkdir_p!(home)
    File.write!(Path.join(home, "desktop-release.json"), Jason.encode!(record))
  end

  # The shell's own record, naming this test VM.
  defp shell!(home, started) do
    File.mkdir_p!(home)

    record = %{
      kind: "macos-app",
      shell_pid: String.to_integer(System.pid()),
      shell_start: started
    }

    File.write!(Path.join(home, "desktop-install.json"), Jason.encode!(record))
  end

  defp install!(home) do
    File.mkdir_p!(home)
    File.write!(Path.join(home, "arbiter.sqlite3"), "")
  end

  describe "data_home/0" do
    test "the desktop app's home on macOS when there is no other install", ctx do
      File.mkdir_p!(ctx.desktop)
      assert LocalServer.data_home() == ctx.desktop
    end

    test "an empty ~/.archeto does not shadow the desktop app's home", ctx do
      File.mkdir_p!(ctx.dot)
      File.mkdir_p!(ctx.desktop)
      assert LocalServer.data_home() == ctx.desktop
    end

    test "~/.archeto wins when it holds an install", ctx do
      File.mkdir_p!(ctx.desktop)

      for marker <- ["arbiter.sqlite3", "archeto.env", "wardmast.env", "current"] do
        File.rm_rf!(ctx.dot)
        File.mkdir_p!(ctx.dot)
        File.write!(Path.join(ctx.dot, marker), "")
        assert LocalServer.data_home() == ctx.dot, "marker #{marker}"
      end
    end

    test "the default home when neither exists", ctx do
      assert LocalServer.data_home() == ctx.dot
    end

    test "a variable wins over everything", ctx do
      record!(ctx.desktop, live_record(57282))
      System.put_env("WARDMAST_DATA_HOME", "/srv/pinned")
      assert LocalServer.data_home() == "/srv/pinned"
    end
  end

  describe "where a new install goes" do
    # A closed or removed app leaves only its directory behind.
    test "deploy and install service agree on the default home", ctx do
      File.mkdir_p!(ctx.desktop)
      root = Path.join(ctx.tmp_dir, "root")

      assert ReleaseFiles.current_link() == Path.join(ctx.dot, "current")

      assert DataHome.resolve_release(root) == %{path: ctx.dot, source: :default}

      # Finding a server still looks in the app's home.
      assert LocalServer.data_home() == ctx.desktop
    end

    test "dead desktop records do not draw an install into the app's home", ctx do
      record!(ctx.desktop, %{live_record(57282) | start_time: "not-this-process"})
      shell!(ctx.desktop, "not-this-process")

      assert ReleaseFiles.data_home() == ctx.dot
    end

    test "deploy takes the app's home while its release runs there", ctx do
      record!(ctx.desktop, live_record(57282))
      assert ReleaseFiles.data_home() == ctx.desktop
    end

    # The release is down for a moment while a deploy restarts it.
    test "deploy keeps the app's home while only its shell runs", ctx do
      shell!(ctx.desktop, live_record(57282).start_time)
      assert ReleaseFiles.data_home() == ctx.desktop
    end

    test "an install in ~/.archeto keeps deploy there beside a running app", ctx do
      install!(ctx.dot)
      record!(ctx.desktop, live_record(57282))
      assert ReleaseFiles.data_home() == ctx.dot
    end

    test "a variable names the home for both", ctx do
      System.put_env("WARDMAST_DATA_HOME", ctx.desktop)

      assert ReleaseFiles.data_home() == ctx.desktop
      assert DataHome.resolve_release(ctx.tmp_dir).path == ctx.desktop
    end
  end

  describe "the server's address" do
    test "takes the port of a live desktop release", ctx do
      record!(ctx.desktop, live_record(57282))
      assert Client.base_url() == "http://127.0.0.1:57282"
    end

    test "takes it from a home a variable names", ctx do
      home = Path.join(ctx.tmp_dir, "named")
      record!(home, live_record(57283))
      System.put_env("WARDMAST_DATA_HOME", home)
      assert Client.base_url() == "http://127.0.0.1:57283"
    end

    test "WARDMAST_HOST wins", ctx do
      record!(ctx.desktop, live_record(57282))
      System.put_env("WARDMAST_HOST", "http://127.0.0.1:9999")
      assert Client.base_url() == "http://127.0.0.1:9999"
    end

    test "WARDMAST_PORT wins", ctx do
      record!(ctx.desktop, live_record(57282))
      System.put_env("WARDMAST_PORT", "5001")
      assert Client.base_url() == "http://127.0.0.1:5001"
    end

    test "4848 when the recorded release is dead", ctx do
      {out, 0} = System.cmd("sh", ["-c", "echo $$"])
      dead = out |> String.trim() |> String.to_integer()
      record!(ctx.desktop, %{pid: dead, port: 57282, start_time: "1"})
      assert Client.base_url() == "http://127.0.0.1:4848"
    end

    test "4848 when the pid was reused by another process", ctx do
      record!(ctx.desktop, %{live_record(57282) | start_time: "not-this-process"})
      assert Client.base_url() == "http://127.0.0.1:4848"
    end

    test "4848 for an unreadable or unsafe record", ctx do
      File.mkdir_p!(ctx.desktop)
      path = Path.join(ctx.desktop, "desktop-release.json")

      for body <- ["{nope", "[]", ~s({"pid":1,"port":57282}), ~s({"pid":2,"port":70000})] do
        File.write!(path, body)
        assert Client.base_url() == "http://127.0.0.1:4848", body
      end
    end

    test "4848 when another install owns the resolved home", ctx do
      install!(ctx.dot)
      record!(ctx.desktop, live_record(57282))
      assert Client.base_url() == "http://127.0.0.1:4848"
    end
  end

  describe "the operator socket" do
    test "is in the desktop app's home, on its port", ctx do
      record!(ctx.desktop, live_record(57282))
      assert OperatorSocket.path() == Path.join(ctx.desktop, "run/operator-57282.sock")
    end

    test "is found in the desktop home even when ~/.archeto holds an install", ctx do
      install!(ctx.dot)
      # A short relative-free path: AF_UNIX paths are capped at ~107 bytes.
      sock = Path.join(ctx.desktop, "run/operator-4848.sock")
      File.mkdir_p!(Path.dirname(sock))
      File.write!(sock, "")
      assert OperatorSocket.path() == sock
    end

    test "when unreachable, names WARDMAST_DATA_HOME and every path tried", ctx do
      install!(ctx.dot)
      File.mkdir_p!(ctx.desktop)

      assert {:error, err} = OperatorSocket.mint(%{})
      assert err.message =~ "WARDMAST_DATA_HOME"
      assert err.message =~ Path.join(ctx.dot, "run/operator-4848.sock")
      assert err.message =~ Path.join(ctx.desktop, "run/operator-4848.sock")
    end

    test "with ARB_OPERATOR_SOCKET set, only that path is tried", ctx do
      path = Path.join(ctx.tmp_dir, "nope.sock")
      System.put_env("ARB_OPERATOR_SOCKET", path)

      assert {:error, err} = OperatorSocket.mint(%{})
      assert err.message =~ path
      refute err.message =~ "WARDMAST_DATA_HOME"
    end
  end

  # `arb doctor` asks for the running release itself.
  describe "doctor's data-home check" do
    test "flags a running desktop release when a variable points elsewhere", ctx do
      record!(ctx.desktop, live_record(57282))
      System.put_env("WARDMAST_DATA_HOME", Path.join(ctx.tmp_dir, "elsewhere"))

      result =
        ArchetoCli.Cmd.Doctor.DataHome.check(unit_file: nil, server: nil, current_target: nil)

      assert result.status == :fail
      assert result.detail =~ ctx.desktop
    end

    test "is green with no variables: the CLI resolved the app's home", ctx do
      record!(ctx.desktop, live_record(57282))

      result =
        ArchetoCli.Cmd.Doctor.DataHome.check(unit_file: nil, server: nil, current_target: nil)

      assert result.status == :ok
      assert result.detail =~ ctx.desktop
    end
  end
end
