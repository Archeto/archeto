defmodule ArchetoCli.Cmd.NodeFetchUrlTest do
  # bd-dd15zd: `node add -o FILE` fetched the values through `nodes.public_url`, which can
  # resolve only inside the cluster. The fetch goes to the server the CLI talks to instead.
  use ExUnit.Case, async: true

  alias ArchetoCli.Client
  alias ArchetoCli.Cmd.Node

  test "the fetch keeps the path and query and swaps the origin for the CLI's server" do
    url = "https://arbiter.svc.cluster.local/nodes/join/values.yaml?name=mesaana&max=3"

    assert Node.__via_base_url__(url) ==
             String.trim_trailing(Client.base_url(), "/") <>
               "/nodes/join/values.yaml?name=mesaana&max=3"
  end

  test "a url without a path is left alone" do
    assert Node.__via_base_url__("not a url") == "not a url"
  end
end
