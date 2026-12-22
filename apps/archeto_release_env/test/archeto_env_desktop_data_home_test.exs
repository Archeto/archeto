defmodule Archeto.EnvDesktopDataHomeTest do
  # bd-pc2vz2: the CLI must look where the desktop app keeps its data. The shell
  # resolves that in Rust, so these tests read `data_home.rs` itself: change one
  # side and this fails.
  use ExUnit.Case, async: false

  alias Archeto.Env

  @data_home_rs Path.expand("../../../desktop/shell-core/src/data_home.rs", __DIR__)

  # The body of `default_for`, split into its macOS and other-platform branches,
  # each as the path segments it joins onto the user's home.
  defp rust_default_segments do
    [_, body] =
      Regex.run(~r/pub fn default_for\(.*?\{\n(.*?)\n\}\n/s, File.read!(@data_home_rs))

    [_, macos, other] =
      Regex.run(~r/if os == "macos" \{(.*?)\} else \{(.*?)\}/s, body)

    segments = fn branch ->
      for [_, seg] <- Regex.scan(~r/\.join\("([^"]+)"\)/, branch), do: seg
    end

    {segments.(macos), segments.(other)}
  end

  test "desktop_data_home/2 is data_home.rs default_for on macOS and elsewhere" do
    {macos, other} = rust_default_segments()
    assert macos != [] and other != []

    assert Env.desktop_data_home("/Users/me", {:unix, :darwin}) ==
             Path.join(["/Users/me" | macos])

    assert Env.desktop_data_home("/home/me", {:unix, :linux}) ==
             Path.join(["/home/me" | other])
  end

  test "every variable the shell reads for the data home is read by the CLI too" do
    rust = File.read!(@data_home_rs)
    [_, resolver] = Regex.run(~r/pub fn resolve_with\(.*?\{\n(.*?)\n\}\n/s, rust)
    vars = for [_, v] <- Regex.scan(~r/var\("([A-Z_]+_DATA_HOME)"\)/, resolver), do: v
    assert "WARDMAST_DATA_HOME" in vars

    for var <- vars do
      assert Env.data_home_from(%{var => "/srv/pinned"}, "/home/me") == "/srv/pinned"
    end
  end

  describe "explicit_data_home/0" do
    @vars ~w(ARCHETO_DATA_HOME WARDMAST_DATA_HOME ARB_DATA_HOME ARBITER_DATA_HOME)

    setup do
      saved = Map.new(@vars, &{&1, System.get_env(&1)})
      saved_app = Application.fetch_env(:archeto, :data_dir)
      Enum.each(@vars, &System.delete_env/1)
      Application.delete_env(:archeto, :data_dir)

      on_exit(fn ->
        Enum.each(saved, fn
          {k, nil} -> System.delete_env(k)
          {k, v} -> System.put_env(k, v)
        end)

        case saved_app do
          {:ok, v} -> Application.put_env(:archeto, :data_dir, v)
          :error -> Application.delete_env(:archeto, :data_dir)
        end
      end)
    end

    test "nil when nothing names a data home, including empty variables" do
      assert Env.explicit_data_home() == nil
      System.put_env("WARDMAST_DATA_HOME", "")
      assert Env.explicit_data_home() == nil
    end

    test "the named home, expanded" do
      System.put_env("WARDMAST_DATA_HOME", "/srv/a/../b")
      assert Env.explicit_data_home() == "/srv/b"
    end
  end
end
