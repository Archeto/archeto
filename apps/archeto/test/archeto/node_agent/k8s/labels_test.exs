defmodule Archeto.NodeAgent.K8s.LabelsTest do
  @moduledoc """
  The label/annotation domain for pods this controller writes (bd-6e5shj, ARC-R4,
  decision L7): new objects carry `archeto.dev/*`, and the pre-rename `wardmast.dev/*`
  keys are still written (so a selector or a pre-rename controller sees the pod) and
  still read (so a pod created before the upgrade is adopted and swept).
  """
  use ExUnit.Case, async: true

  alias Archeto.NodeAgent.K8s.Labels

  test "keys live under archeto.dev, with the wardmast.dev twin" do
    assert Labels.key("run") == "archeto.dev/run"
    assert Labels.legacy_key("run") == "wardmast.dev/run"
  end

  test "put/3 writes both domains" do
    assert Labels.put(%{"a" => "b"}, "run", "r1") == %{
             "a" => "b",
             "archeto.dev/run" => "r1",
             "wardmast.dev/run" => "r1"
           }
  end

  test "fetch/2 prefers the new key and falls back to the legacy one" do
    assert Labels.fetch(%{"archeto.dev/run" => "new", "wardmast.dev/run" => "old"}, "run") ==
             "new"

    assert Labels.fetch(%{"wardmast.dev/run" => "old"}, "run") == "old"
    assert Labels.fetch(%{"archeto.dev/run" => "new"}, "run") == "new"
    assert Labels.fetch(%{}, "run") == nil
    assert Labels.fetch(nil, "run") == nil
  end

  test "drop/2 removes both domains" do
    labels = Labels.put(Labels.put(%{"keep" => "1"}, "run", "r"), "task", "t")
    assert Labels.drop(labels, ["run", "task"]) == %{"keep" => "1"}
  end

  test "keys/1 lists both spellings, for selecting the labels to carry over" do
    assert Labels.keys(["node"]) == ["archeto.dev/node", "wardmast.dev/node"]
  end

  test "selector/1 stays on the legacy keys: every pod carries them until R8" do
    assert Labels.selector(%{"install" => "i1", "node" => "n1"}) == %{
             "wardmast.dev/install" => "i1",
             "wardmast.dev/node" => "n1"
           }
  end
end
