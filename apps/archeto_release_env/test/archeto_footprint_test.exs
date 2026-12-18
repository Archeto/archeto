defmodule Archeto.FootprintTest do
  use ExUnit.Case, async: true

  alias Archeto.Footprint

  @moduletag :tmp_dir

  describe "names per generation" do
    test "the Archeto names (R5) and the Wardmast names they replace" do
      assert Footprint.unit_name(:archeto) == "archeto.service"
      assert Footprint.unit_name(:wardmast) == "wardmast.service"
      assert Footprint.logrotate_service_name(:archeto) == "archeto-logrotate.service"
      assert Footprint.logrotate_timer_name(:wardmast) == "wardmast-logrotate.timer"
      assert Footprint.launchd_label(:archeto) == "com.archeto.server"
      assert Footprint.plist_file_name(:wardmast) == "com.wardmast.server.plist"
      assert Footprint.env_file_name(:archeto) == "archeto.env"
      assert Footprint.log_file_name(:wardmast) == "wardmast.log"
      assert Footprint.checkout_env_file_name(:archeto) == ".archeto.env"
      assert Footprint.release_script(:archeto) == "archeto"
      assert Footprint.release_script(:wardmast) == "wardmast"
      assert Footprint.service_user(:wardmast) == "_wardmast"
      assert Footprint.daemon_log_dir(:archeto) == "/Library/Logs/Archeto"
    end

    test "new first" do
      assert Footprint.generations() == [:archeto, :wardmast]
    end
  end

  describe "installed_generation/2" do
    test "the generation whose file exists in one of the dirs, new first; else :archeto", %{
      tmp_dir: tmp
    } do
      [a, b] = for d <- ~w(a b), do: Path.join(tmp, d)
      Enum.each([a, b], &File.mkdir_p!/1)

      assert Footprint.installed_generation([a, b], &Footprint.unit_name/1) == :archeto

      File.write!(Path.join(b, "wardmast.service"), "")
      assert Footprint.installed_generation([a, b], &Footprint.unit_name/1) == :wardmast

      File.write!(Path.join(a, "archeto.service"), "")
      assert Footprint.installed_generation([a, b], &Footprint.unit_name/1) == :archeto
    end

    test "a missing dir is no install", %{tmp_dir: tmp} do
      assert Footprint.installed_generation(
               [Path.join(tmp, "nope")],
               &Footprint.plist_file_name/1
             ) ==
               :archeto
    end
  end

  describe "data home artifacts: new name when present, else the old one, else new" do
    test "env_file/1", %{tmp_dir: home} do
      assert Footprint.env_file(home) == Path.join(home, "archeto.env")

      File.write!(Path.join(home, "wardmast.env"), "")
      assert Footprint.env_file(home) == Path.join(home, "wardmast.env")

      File.write!(Path.join(home, "archeto.env"), "")
      assert Footprint.env_file(home) == Path.join(home, "archeto.env")
    end

    test "server_log/1 (the #1603 class: rotate the file the unit writes)", %{tmp_dir: home} do
      log = Path.join(home, "log")
      assert Footprint.server_log(home) == Path.join(log, "archeto.log")

      File.mkdir_p!(log)
      File.write!(Path.join(log, "wardmast.log"), "")
      assert Footprint.server_log(home) == Path.join(log, "wardmast.log")

      File.write!(Path.join(log, "archeto.log"), "")
      assert Footprint.server_log(home) == Path.join(log, "archeto.log")
    end

    test "checkout_env_file/1", %{tmp_dir: root} do
      assert Footprint.checkout_env_file(root) == Path.join(root, ".archeto.env")
      File.write!(Path.join(root, ".wardmast.env"), "")
      assert Footprint.checkout_env_file(root) == Path.join(root, ".wardmast.env")
    end

    test "config_dir/1 (the recorded primary checkout lives under it)", %{tmp_dir: config} do
      assert Footprint.config_dir(config) == Path.join(config, "archeto")
      File.mkdir_p!(Path.join(config, "wardmast"))
      assert Footprint.config_dir(config) == Path.join(config, "wardmast")
      File.mkdir_p!(Path.join(config, "archeto"))
      assert Footprint.config_dir(config) == Path.join(config, "archeto")
    end

    test "a plain file does not stand in for a directory", %{tmp_dir: config} do
      File.write!(Path.join(config, "wardmast"), "")
      assert Footprint.config_dir(config) == Path.join(config, "archeto")
    end
  end

  describe "worker_cache_dir/2 (provider logins, #1804-style fallback per dir)" do
    test "~/.cache/archeto/<leaf> when present, else ~/.cache/arbiter/<leaf>, else new", %{
      tmp_dir: cache
    } do
      new = Path.join([cache, "archeto", "worker-claude"])
      old = Path.join([cache, "arbiter", "worker-claude"])

      assert Footprint.worker_cache_dir(cache, "worker-claude") == new

      File.mkdir_p!(old)
      assert Footprint.worker_cache_dir(cache, "worker-claude") == old
      # Other providers are resolved on their own.
      assert Footprint.worker_cache_dir(cache, "worker-qwen") ==
               Path.join([cache, "archeto", "worker-qwen"])

      File.mkdir_p!(new)
      assert Footprint.worker_cache_dir(cache, "worker-claude") == new
    end

    test "worker_cache_dirs/2 names both candidates, current first", %{tmp_dir: cache} do
      assert Footprint.worker_cache_dirs(cache, "worker-agy") == [
               Path.join([cache, "archeto", "worker-agy"]),
               Path.join([cache, "arbiter", "worker-agy"])
             ]
    end
  end

  describe "env_files/1 (what the worker jail masks)" do
    test "every env file of any generation, with the migrate scripts' backups", %{tmp_dir: home} do
      secrets =
        ~w(archeto.env archeto.env.pre-migrate archeto.env.rolled-back wardmast.env
           wardmast.env.pre-migrate arbiter.env arbiter.env.backup)

      for f <- secrets, do: File.write!(Path.join(home, f), "SECRET_KEY_BASE=x\n")

      for f <- ~w(arbiter.sqlite3 release.cookie notes.env archeto.envy),
          do: File.write!(Path.join(home, f), "")

      File.mkdir_p!(Path.join(home, "wardmast.env.d"))

      assert Footprint.env_files(home) == Enum.map(Enum.sort(secrets), &Path.join(home, &1))
    end

    test "a missing data home has none", %{tmp_dir: tmp} do
      assert Footprint.env_files(Path.join(tmp, "nope")) == []
    end
  end
end
