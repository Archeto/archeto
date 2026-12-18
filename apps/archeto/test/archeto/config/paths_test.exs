defmodule Archeto.Config.PathsTest do
  use ExUnit.Case, async: false

  alias Archeto.Config.Paths

  # async: false — we mutate both process env and the :archeto application
  # env for :worktree_root / :output_log_root.

  setup do
    prior_env_wt = Archeto.Env.get("WARDMAST_WORKTREE_ROOT")
    prior_env_log = Archeto.Env.get("WARDMAST_OUTPUT_LOG_ROOT")
    prior_env_cache = Archeto.Env.get("WARDMAST_CACHE_ROOT")
    prior_cfg_cache = Application.get_env(:archeto, :cache_root)
    prior_cfg_wt = Application.get_env(:archeto, :worktree_root)
    prior_cfg_log = Application.get_env(:archeto, :output_log_root)
    prior_env_sess = Archeto.Env.get("WARDMAST_COORDINATOR_SESSION_DIRS")
    prior_cfg_sess = Application.get_env(:archeto, :coordinator_session_dirs)

    on_exit(fn ->
      restore_env("WARDMAST_WORKTREE_ROOT", prior_env_wt)
      restore_env("WARDMAST_OUTPUT_LOG_ROOT", prior_env_log)
      restore_env("WARDMAST_CACHE_ROOT", prior_env_cache)
      restore_cfg(:cache_root, prior_cfg_cache)
      restore_env("WARDMAST_COORDINATOR_SESSION_DIRS", prior_env_sess)
      restore_cfg(:worktree_root, prior_cfg_wt)
      restore_cfg(:output_log_root, prior_cfg_log)
      restore_cfg(:coordinator_session_dirs, prior_cfg_sess)
    end)

    System.delete_env("WARDMAST_CACHE_ROOT")
    Application.delete_env(:archeto, :cache_root)

    :ok
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, val), do: System.put_env(key, val)

  defp restore_cfg(key, nil), do: Application.delete_env(:archeto, key)
  defp restore_cfg(key, val), do: Application.put_env(:archeto, key, val)

  describe "explicit_primary_checkout/0 (bd-6dpdwm)" do
    setup do
      home = Path.join(System.tmp_dir!(), "paths_home_#{System.unique_integer([:positive])}")
      File.mkdir_p!(home)

      prior =
        for k <- ["HOME", "WARDMAST_PRIMARY_CHECKOUT", "ARB_HOME"], do: {k, System.get_env(k)}

      prior_cfg = Application.get_env(:archeto, :primary_checkout)

      System.put_env("HOME", home)
      System.delete_env("WARDMAST_PRIMARY_CHECKOUT")
      System.delete_env("ARB_HOME")
      Application.delete_env(:archeto, :primary_checkout)

      on_exit(fn ->
        Enum.each(prior, fn {k, v} -> restore_env(k, v) end)
        restore_cfg(:primary_checkout, prior_cfg)
        File.rm_rf(home)
      end)

      %{home: home}
    end

    test "is nil when nothing is configured, though primary_checkout/0 still guesses", %{
      home: home
    } do
      assert Paths.explicit_primary_checkout() == nil
      assert Paths.primary_checkout() == Path.join(home, "dev/arbiter")
    end

    test "returns the env override" do
      System.put_env("WARDMAST_PRIMARY_CHECKOUT", "/srv/example/env")
      assert Paths.explicit_primary_checkout() == "/srv/example/env"
    end

    test "returns application config" do
      Application.put_env(:archeto, :primary_checkout, "/srv/example/cfg")
      assert Paths.explicit_primary_checkout() == "/srv/example/cfg"
    end

    test "returns the install-service recorded home", %{home: home} do
      File.mkdir_p!(Path.join(home, ".config/wardmast"))
      File.write!(Path.join(home, ".config/wardmast/home"), "/srv/example/recorded\n")
      assert Paths.explicit_primary_checkout() == "/srv/example/recorded"
    end

    # R5: scripts/migrate-to-archeto.sh moves ~/.config/wardmast to
    # ~/.config/archeto; a fresh `install service` records it there.
    test "prefers the recorded home under ~/.config/archeto", %{home: home} do
      File.mkdir_p!(Path.join(home, ".config/wardmast"))
      File.write!(Path.join(home, ".config/wardmast/home"), "/srv/example/old\n")
      File.mkdir_p!(Path.join(home, ".config/archeto"))
      File.write!(Path.join(home, ".config/archeto/home"), "/srv/example/new\n")
      assert Paths.explicit_primary_checkout() == "/srv/example/new"
    end

    test "agrees with primary_checkout/0 whenever something is explicit" do
      Application.put_env(:archeto, :primary_checkout, "/srv/example/cfg")
      assert Paths.explicit_primary_checkout() == Paths.primary_checkout()
    end
  end

  describe "server_log_path/0 (bd-6f5dmo)" do
    setup do
      keys = ["WARDMAST_SERVER_LOG", "WARDMAST_DATA_HOME", "WARDMAST_HOME", "ARB_HOME"]
      prior = Map.new(keys, &{&1, System.get_env(&1)})
      prior_cfg = Application.get_env(:archeto, :server_log_path)
      Application.delete_env(:archeto, :server_log_path)
      Enum.each(keys, &System.delete_env/1)

      on_exit(fn ->
        Enum.each(prior, fn {k, v} -> restore_env(k, v) end)
        restore_cfg(:server_log_path, prior_cfg)
      end)
    end

    test "follows WARDMAST_DATA_HOME" do
      System.put_env("WARDMAST_DATA_HOME", "/data/ward")
      assert Paths.server_log_path() == "/data/ward/log/archeto.log"
    end

    # #1603 class: the rotator must watch the file the installed unit writes.
    # An install scripts/migrate-to-archeto.sh has not moved yet still
    # writes log/wardmast.log; a migrated or fresh one writes archeto.log.
    @tag :tmp_dir
    test "an un-migrated data home keeps its log/wardmast.log", %{tmp_dir: home} do
      System.put_env("WARDMAST_DATA_HOME", home)
      File.mkdir_p!(Path.join(home, "log"))
      File.write!(Path.join(home, "log/wardmast.log"), "")
      assert Paths.server_log_path() == Path.join(home, "log/wardmast.log")

      File.rename!(Path.join(home, "log/wardmast.log"), Path.join(home, "log/archeto.log"))
      assert Paths.server_log_path() == Path.join(home, "log/archeto.log")
    end

    test "WARDMAST_HOME is not a data home (bd-88syir)" do
      System.put_env("WARDMAST_HOME", "/data/ward")
      assert Paths.server_log_path() == default_server_log()
    end

    test "ARB_HOME (the checkout in dev mode) does not move the log path" do
      System.put_env("ARB_HOME", "/src/checkout")
      assert Paths.server_log_path() == default_server_log()
    end

    test "the plist's exported WARDMAST_SERVER_LOG is what the rotator watches" do
      System.put_env("ARB_HOME", "/data/home")
      System.put_env("WARDMAST_SERVER_LOG", "/data/home/.wardmast/log/wardmast.log")
      assert Paths.server_log_path() == "/data/home/.wardmast/log/wardmast.log"
    end

    test "WARDMAST_SERVER_LOG still overrides" do
      System.put_env("ARB_HOME", "/data/home")
      System.put_env("WARDMAST_SERVER_LOG", "/x/y.log")
      assert Paths.server_log_path() == "/x/y.log"
    end

    test "defaults to the default data home's log when no data home is set" do
      assert Paths.server_log_path() == default_server_log()

      assert Path.dirname(default_server_log()) ==
               Path.join(Archeto.Env.default_data_home(System.user_home!()), "log")
    end
  end

  # Which home (and which generation's log name) depends on what exists under
  # the VM's user home, so ask the resolvers rather than assume ~/.wardmast.
  defp default_server_log,
    do: Archeto.Footprint.server_log(Archeto.Env.default_data_home(System.user_home!()))

  describe "worktree_root/0" do
    test "env var wins over app config and default" do
      System.put_env("WARDMAST_WORKTREE_ROOT", "/tmp/from-env-wt")
      Application.put_env(:archeto, :worktree_root, "/tmp/from-config-wt")

      assert Paths.worktree_root() == "/tmp/from-env-wt"
    end

    test "app config wins over default when env var is unset" do
      System.delete_env("WARDMAST_WORKTREE_ROOT")
      Application.put_env(:archeto, :worktree_root, "/tmp/from-config-wt")

      assert Paths.worktree_root() == "/tmp/from-config-wt"
    end

    test "falls back to a $HOME-relative default when nothing is set" do
      System.delete_env("WARDMAST_WORKTREE_ROOT")
      Application.delete_env(:archeto, :worktree_root)

      assert Paths.worktree_root() == Path.expand("~/dev/arbiter-worktrees")
    end

    test "raises a named-env-var error instead of crashing on a missing HOME" do
      System.delete_env("WARDMAST_WORKTREE_ROOT")
      Application.delete_env(:archeto, :worktree_root)
      prior_home = System.get_env("HOME")
      System.delete_env("HOME")

      try do
        assert_raise RuntimeError, ~r/WARDMAST_WORKTREE_ROOT/, fn ->
          Paths.worktree_root()
        end
      after
        restore_env("HOME", prior_home)
      end
    end
  end

  describe "output_log_root/0" do
    test "env var wins over app config and default" do
      System.put_env("WARDMAST_OUTPUT_LOG_ROOT", "/tmp/from-env-log")
      Application.put_env(:archeto, :output_log_root, "/tmp/from-config-log")

      assert Paths.output_log_root() == "/tmp/from-env-log"
    end

    test "app config wins over default when env var is unset" do
      System.delete_env("WARDMAST_OUTPUT_LOG_ROOT")
      Application.put_env(:archeto, :output_log_root, "/tmp/from-config-log")

      assert Paths.output_log_root() == "/tmp/from-config-log"
    end

    test "falls back to a $HOME-relative default when nothing is set" do
      System.delete_env("WARDMAST_OUTPUT_LOG_ROOT")
      Application.delete_env(:archeto, :output_log_root)

      assert Paths.output_log_root() == Path.expand("~/dev/arbiter-worker-logs")
    end
  end

  describe "coordinator_session_dirs/0" do
    test "defaults to none — metering is opt-in, never a guessed home directory" do
      System.delete_env("WARDMAST_COORDINATOR_SESSION_DIRS")
      Application.delete_env(:archeto, :coordinator_session_dirs)
      assert Paths.coordinator_session_dirs() == []
    end

    test "the env var takes a colon- or comma-separated list, ~ expanded" do
      System.put_env("WARDMAST_COORDINATOR_SESSION_DIRS", "/tmp/a:/tmp/b,/tmp/c")
      assert Paths.coordinator_session_dirs() == ["/tmp/a", "/tmp/b", "/tmp/c"]
    end

    test "application config accepts a list or a single string" do
      System.delete_env("WARDMAST_COORDINATOR_SESSION_DIRS")
      Application.put_env(:archeto, :coordinator_session_dirs, ["/tmp/x", "/tmp/y"])
      assert Paths.coordinator_session_dirs() == ["/tmp/x", "/tmp/y"]

      Application.put_env(:archeto, :coordinator_session_dirs, "/tmp/z")
      assert Paths.coordinator_session_dirs() == ["/tmp/z"]
    end

    test "blank entries are dropped rather than becoming the cwd" do
      System.put_env("WARDMAST_COORDINATOR_SESSION_DIRS", "/tmp/a::,  ,/tmp/b")
      assert Paths.coordinator_session_dirs() == ["/tmp/a", "/tmp/b"]
    end
  end

  describe "worker_tmp_root/0 defaults" do
    test "resolves the absolute default with nothing configured" do
      keys = ["WARDMAST_WORKER_TMP_ROOT", "WARDMAST_SCRATCH_ROOT"]
      prior_env = Enum.map(keys, &{&1, System.get_env(&1)})

      prior_cfg = [
        worker_tmp_root: Application.get_env(:archeto, :worker_tmp_root),
        scratch_root: Application.get_env(:archeto, :scratch_root)
      ]

      on_exit(fn ->
        Enum.each(prior_env, fn {k, v} -> restore_env(k, v) end)
        Enum.each(prior_cfg, fn {k, v} -> restore_cfg(k, v) end)
      end)

      Enum.each(keys, &System.delete_env/1)
      Application.delete_env(:archeto, :worker_tmp_root)
      Application.delete_env(:archeto, :scratch_root)

      assert Paths.worker_tmp_root() == Path.join(Paths.scratch_root(), "worker-tmp")
      assert Path.type(Paths.worker_tmp_root()) == :absolute
    end
  end
end
