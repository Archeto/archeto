defmodule ArchetoCli.LegacyInvocationTest do
  use ExUnit.Case, async: true

  alias ArchetoCli.Main

  describe "legacy_invocation_notice/1" do
    test "`ward` and `wm` are deprecated and point at `archeto` and `ato`" do
      for name <- ~w(ward wm) do
        notice = Main.legacy_invocation_notice("/home/u/.local/bin/#{name}")
        assert notice =~ "`#{name}` is deprecated"
        assert notice =~ "use `archeto` (or `ato`)"
      end
    end

    test "`archeto` and `ato` are silent: they are the same binary" do
      assert Main.legacy_invocation_notice("/home/u/.local/bin/archeto") == nil
      assert Main.legacy_invocation_notice("/home/u/.local/bin/ato") == nil
    end

    test "`arb` stays silent here: inside a worker it is the frozen worker-contract binary" do
      assert Main.legacy_invocation_notice("/usr/local/bin/arb") == nil
      assert Main.legacy_invocation_notice("/opt/arb.escript") == nil
    end

    test "an unknown or missing script name is silent" do
      assert Main.legacy_invocation_notice(nil) == nil
      assert Main.legacy_invocation_notice("") == nil
    end
  end
end
