defmodule ArchetoCli.Cmd.InstallService.DataHomeTest do
  # async: false — mutates env vars and the :archeto app env.
  use ExUnit.Case, async: false

  alias ArchetoCli.Cmd.InstallService.DataHome

  setup do
    names = ~w(ARB_HOME ARCHETO_DATA_HOME WARDMAST_DATA_HOME ARB_DATA_HOME ARBITER_DATA_HOME)
    saved = for k <- names, do: {k, System.get_env(k)}
    prior_dir = Application.fetch_env(:archeto, :data_dir)
    for k <- names, do: System.delete_env(k)
    Process.delete(:bd2_arbiter_home)

    tmp = Path.join(System.tmp_dir!(), "arb-dh-unit-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)

    on_exit(fn ->
      for {k, v} <- saved, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))

      case prior_dir do
        {:ok, v} -> Application.put_env(:archeto, :data_dir, v)
        :error -> Application.delete_env(:archeto, :data_dir)
      end

      File.rm_rf(tmp)
    end)

    {:ok, tmp: tmp}
  end

  defp release_bin!(home) do
    bin = Path.join([home, "current", "bin", "wardmast"])
    File.mkdir_p!(Path.dirname(bin))
    File.write!(bin, "#!/bin/sh\n")
  end

  describe "resolve_release/1" do
    test "defaults to Archeto.Env.data_home/0 (<HOME>/.wardmast), source :default", %{tmp: tmp} do
      # `System.user_home!/0` is fixed at VM boot, so `HOME=<dir>` is pinned
      # here through the seam `Archeto.Env.data_home/0` consults first.
      scratch = Path.join(tmp, "scratch-home/.wardmast")
      Application.put_env(:archeto, :data_dir, scratch)

      assert DataHome.resolve_release(tmp) == %{path: scratch, source: :default}
    end

    test "ARB_HOME with a nested release derives <ARB_HOME>/.wardmast", %{tmp: tmp} do
      release_bin!(Path.join(tmp, ".wardmast"))
      System.put_env("ARB_HOME", tmp)

      assert DataHome.resolve_release(tmp) ==
               %{path: Path.join(tmp, ".wardmast"), source: :arb_home_release}
    end

    test "ARB_HOME that holds current/ itself is the data home", %{tmp: tmp} do
      release_bin!(tmp)
      System.put_env("ARB_HOME", tmp)

      assert DataHome.resolve_release(tmp) == %{path: tmp, source: :arb_home_release}
    end

    test "ARB_HOME with no release yet falls back to <ARB_HOME>/.archeto (fresh, R5)", %{
      tmp: tmp
    } do
      System.put_env("ARB_HOME", tmp)

      assert DataHome.resolve_release(tmp).path == Path.join(tmp, ".archeto")
    end

    test "ARB_HOME with no release yet keeps an existing <ARB_HOME>/.wardmast", %{tmp: tmp} do
      File.mkdir_p!(Path.join(tmp, ".wardmast"))
      System.put_env("ARB_HOME", tmp)

      assert DataHome.resolve_release(tmp).path == Path.join(tmp, ".wardmast")
    end

    test "an explicit WARDMAST_DATA_HOME beats ARB_HOME", %{tmp: tmp} do
      release_bin!(Path.join(tmp, ".wardmast"))
      System.put_env("ARB_HOME", tmp)
      System.put_env("WARDMAST_DATA_HOME", "/srv/explicit")

      assert DataHome.resolve_release(tmp) == %{path: "/srv/explicit", source: :explicit_env}
    end

    test "legacy ARB_DATA_HOME counts as explicit; empty values do not", %{tmp: tmp} do
      System.put_env("ARB_DATA_HOME", "/srv/legacy")
      System.put_env("WARDMAST_DATA_HOME", "")
      assert DataHome.resolve_release(tmp).source == :explicit_env
      assert DataHome.explicit() == "/srv/legacy"

      System.delete_env("ARB_DATA_HOME")
      assert DataHome.explicit() == nil
    end

    # #1643 class: after scripts/migrate-to-archeto.sh the operator's shell and
    # env file say ARCHETO_DATA_HOME; a re-run of `install service` that ignored
    # it would pin the unit somewhere else than the server and the CLI use.
    test "ARCHETO_DATA_HOME is explicit and beats WARDMAST_DATA_HOME", %{tmp: tmp} do
      System.put_env("ARCHETO_DATA_HOME", "/srv/archeto")
      System.put_env("WARDMAST_DATA_HOME", "/srv/ward")

      assert DataHome.explicit() == "/srv/archeto"
      assert DataHome.resolve_release(tmp) == %{path: "/srv/archeto", source: :explicit_env}

      System.put_env("ARCHETO_DATA_HOME", "")
      assert DataHome.explicit() == "/srv/ward"
    end

    test "ARB_HOME with no release yet and an existing <ARB_HOME>/.archeto uses it", %{tmp: tmp} do
      File.mkdir_p!(Path.join(tmp, ".archeto"))
      System.put_env("ARB_HOME", tmp)

      assert DataHome.resolve_release(tmp).path == Path.join(tmp, ".archeto")
    end
  end

  describe "resolve/1 (dev checkout)" do
    test "never derives from ARB_HOME; exports only an explicit value", %{tmp: tmp} do
      File.mkdir_p!(Path.join(tmp, "apps"))
      File.write!(Path.join(tmp, "mix.exs"), "# checkout\n")
      System.put_env("ARB_HOME", tmp)
      Application.put_env(:archeto, :data_dir, Path.join(tmp, "default-data"))

      assert DataHome.resolve(tmp) ==
               %{path: Path.join(tmp, "default-data"), source: :default}

      System.put_env("WARDMAST_DATA_HOME", "/srv/explicit")
      assert DataHome.resolve(tmp) == %{path: "/srv/explicit", source: :explicit_env}
    end
  end
end
