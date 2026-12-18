defmodule Archeto.EnvDataHomeTest do
  # Mutates the OS environment (HOME, WARDMAST_DATA_HOME, ...) and the
  # `:archeto` app env, both global.
  use ExUnit.Case, async: false

  alias Archeto.Env

  @vars ~w(ARCHETO_DATA_HOME WARDMAST_DATA_HOME ARB_DATA_HOME ARBITER_DATA_HOME ARB_HOME WARDMAST_HOME)

  setup do
    prior = Map.new(@vars, &{&1, System.get_env(&1)})
    prior_cfg = Application.fetch_env(:archeto, :data_dir)

    Enum.each(@vars, &System.delete_env/1)
    Application.delete_env(:archeto, :data_dir)
    Env.reset_warnings()

    on_exit(fn ->
      Enum.each(prior, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)

      case prior_cfg do
        {:ok, v} -> Application.put_env(:archeto, :data_dir, v)
        :error -> Application.delete_env(:archeto, :data_dir)
      end

      Env.reset_warnings()
    end)
  end

  # `System.user_home/0` is fixed by the VM, not re-read from `$HOME` per call, so
  # assert against it rather than mutating HOME. Which home directory that is
  # depends on what exists there (`default_data_home/1`, tested on its own below).
  defp default_home, do: Env.default_data_home(System.user_home!())

  describe "data_home/0 precedence" do
    test "defaults to the directory chain under the user home" do
      assert Env.data_home() == default_home()
    end

    test "WARDMAST_DATA_HOME beats the HOME default" do
      System.put_env("WARDMAST_DATA_HOME", "/srv/ward")
      assert Env.data_home() == "/srv/ward"
    end

    test "legacy ARB_DATA_HOME is honoured through the shim" do
      System.put_env("ARB_DATA_HOME", "/srv/legacy")
      assert Env.data_home() == "/srv/legacy"
    end

    test "WARDMAST_DATA_HOME beats ARB_DATA_HOME" do
      System.put_env("WARDMAST_DATA_HOME", "/srv/new")
      System.put_env("ARB_DATA_HOME", "/srv/legacy")
      assert Env.data_home() == "/srv/new"
    end

    test "the :data_dir app env (test seam) beats the environment" do
      System.put_env("WARDMAST_DATA_HOME", "/srv/ward")
      Application.put_env(:archeto, :data_dir, "/seam/dir")
      assert Env.data_home() == "/seam/dir"
    end
  end

  describe "data_home/0 empty values and expansion" do
    test "an empty WARDMAST_DATA_HOME falls through to the default" do
      System.put_env("WARDMAST_DATA_HOME", "")
      assert Env.data_home() == default_home()
    end

    test "an empty WARDMAST_DATA_HOME does not shadow ARB_DATA_HOME (as in env.sh)" do
      System.put_env("WARDMAST_DATA_HOME", "")
      System.put_env("ARB_DATA_HOME", "/srv/legacy")
      assert Env.data_home() == "/srv/legacy"
    end

    test "an empty :data_dir falls through to the environment" do
      System.put_env("WARDMAST_DATA_HOME", "/srv/ward")
      Application.put_env(:archeto, :data_dir, "")
      assert Env.data_home() == "/srv/ward"
    end

    test "a non-binary :data_dir is ignored" do
      Application.put_env(:archeto, :data_dir, nil)
      assert Env.data_home() == default_home()
    end

    test "~ in WARDMAST_DATA_HOME expands against HOME" do
      System.put_env("WARDMAST_DATA_HOME", "~/custom")
      assert Env.data_home() == Path.join(System.user_home!(), "custom")
    end

    test "~ in :data_dir expands against HOME" do
      Application.put_env(:archeto, :data_dir, "~/seam")
      assert Env.data_home() == Path.join(System.user_home!(), "seam")
    end

    test "a relative value is expanded to an absolute path" do
      System.put_env("WARDMAST_DATA_HOME", "/srv/a/../b")
      assert Env.data_home() == "/srv/b"
    end
  end

  describe "ARCHETO_DATA_HOME" do
    test "beats WARDMAST_DATA_HOME and ARB_DATA_HOME" do
      System.put_env("ARCHETO_DATA_HOME", "/srv/archeto")
      System.put_env("WARDMAST_DATA_HOME", "/srv/ward")
      System.put_env("ARB_DATA_HOME", "/srv/legacy")
      assert Env.data_home() == "/srv/archeto"
    end

    test "an empty ARCHETO_DATA_HOME falls through to WARDMAST_DATA_HOME" do
      System.put_env("ARCHETO_DATA_HOME", "")
      System.put_env("WARDMAST_DATA_HOME", "/srv/ward")
      assert Env.data_home() == "/srv/ward"
    end

    test "legacy ARBITER_DATA_HOME is honoured" do
      System.put_env("ARBITER_DATA_HOME", "/srv/arbiter")
      assert Env.data_home() == "/srv/arbiter"
    end
  end

  describe "default_data_home/1 (the directory fallback chain)" do
    @describetag :tmp_dir

    test "prefers ~/.archeto when it exists, even if the older homes do too", %{tmp_dir: home} do
      File.mkdir_p!(Path.join(home, ".archeto"))
      File.mkdir_p!(Path.join(home, ".wardmast"))
      File.mkdir_p!(Path.join(home, ".arbiter"))
      assert Env.default_data_home(home) == Path.join(home, ".archeto")
    end

    test "falls back to ~/.wardmast, then ~/.arbiter", %{tmp_dir: home} do
      File.mkdir_p!(Path.join(home, ".arbiter"))
      assert Env.default_data_home(home) == Path.join(home, ".arbiter")

      File.mkdir_p!(Path.join(home, ".wardmast"))
      assert Env.default_data_home(home) == Path.join(home, ".wardmast")
    end

    # R5 (the install-footprint release): a fresh install starts on the Archeto name.
    test "a plain file does not count; nothing present means ~/.archeto", %{tmp_dir: home} do
      assert Env.default_data_home(home) == Path.join(home, ".archeto")

      File.write!(Path.join(home, ".wardmast"), "not a dir")
      assert Env.default_data_home(home) == Path.join(home, ".archeto")
    end

    test "a symlink to a directory counts (the ~/.wardmast -> ~/.archeto migration shape)",
         %{tmp_dir: home} do
      File.mkdir_p!(Path.join(home, "real"))
      File.ln_s!(Path.join(home, "real"), Path.join(home, ".archeto"))
      assert Env.default_data_home(home) == Path.join(home, ".archeto")
    end
  end

  describe "data_home_from/2 (another process's environment)" do
    @describetag :tmp_dir

    test "no variable: the directory chain under the given home", %{tmp_dir: home} do
      assert Env.data_home_from(%{}, home) == Path.join(home, ".archeto")
      File.mkdir_p!(Path.join(home, ".wardmast"))
      assert Env.data_home_from(%{}, home) == Path.join(home, ".wardmast")
    end

    test "the same precedence as data_home/0; empty counts as unset", %{tmp_dir: home} do
      env = %{
        "ARCHETO_DATA_HOME" => "",
        "WARDMAST_DATA_HOME" => "/srv/ward",
        "ARB_DATA_HOME" => "/srv/legacy"
      }

      assert Env.data_home_from(env, home) == "/srv/ward"
      assert Env.data_home_from(%{env | "ARCHETO_DATA_HOME" => "/srv/a"}, home) == "/srv/a"
      assert Env.data_home_from(%{"ARBITER_DATA_HOME" => "/srv/arb"}, home) == "/srv/arb"
    end

    test "`~` expands against the given home, not this VM's", %{tmp_dir: home} do
      assert Env.data_home_from(%{"WARDMAST_DATA_HOME" => "~/.archeto"}, home) ==
               Path.join(home, ".archeto")
    end

    test "ignores this VM's environment and the :data_dir seam", %{tmp_dir: home} do
      System.put_env("WARDMAST_DATA_HOME", "/srv/mine")
      Application.put_env(:archeto, :data_dir, "/seam/dir")
      assert Env.data_home_from(%{}, home) == Path.join(home, ".archeto")
    end

    test "a legacy spelling logs no deprecation (it is not this VM's setting)", %{tmp_dir: home} do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Env.data_home_from(%{"ARB_DATA_HOME" => "/srv/legacy"}, home) == "/srv/legacy"
        end)

      refute log =~ "deprecated"
    end
  end

  describe "data_home/0 ignores ambient variables" do
    test "ARB_HOME (the dev checkout) is ignored" do
      System.put_env("ARB_HOME", "/src/checkout")
      assert Env.data_home() == default_home()
    end

    test "WARDMAST_HOME is ignored" do
      System.put_env("WARDMAST_HOME", "/srv/ward-home")
      assert Env.data_home() == default_home()
    end
  end
end
