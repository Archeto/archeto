defmodule ArchetoCli.BrandHelpTest do
  # Help and error hints must name the installed binary: the Homebrew formula
  # ships no `arb` (#1966).
  use ExUnit.Case, async: true

  # `arb done` is the worker-container contract, where `arb`
  # is the binary on PATH.
  @old ~r/\barb (?!done\b)(?=[a-z<\[-])|bin\/arb\b/

  test "no command's help names the old `arb` binary" do
    {:ok, modules} = :application.get_key(:archeto_cli, :modules)

    offenders =
      for module <- modules,
          {:docs_v1, _, _, _, %{"en" => doc}, _, _} <- [Code.fetch_docs(module)],
          String.starts_with?(inspect(module), "ArchetoCli.Cmd."),
          Regex.match?(@old, doc),
          do: module

    assert offenders == []
  end

  test "the operator socket hint names the binary with a shell-safe host placeholder" do
    for file <- ["operator_socket.ex", "cmd/mcp.ex"] do
      source = File.read!(Path.expand("../../lib/archeto_cli/#{file}", __DIR__))
      assert source =~ "ssh HOST archeto mcp token mint"
      refute source =~ "ssh <host>"
    end
  end

  test "the brand constant is the installed binary name" do
    assert Archeto.Brand.cli() == "archeto"
  end
end
