defmodule Wardmast.Worker.ImageLabelsTest do
  use ExUnit.Case, async: true

  alias Wardmast.Worker.ImageLabels

  test "reads a label under either namespace, archeto first" do
    assert ImageLabels.get(%{"arbiter.cli-set" => "a"}, "cli-set") == "a"
    assert ImageLabels.get(%{"archeto.cli-set" => "b"}, "cli-set") == "b"

    assert ImageLabels.get(%{"arbiter.cli-set" => "a", "archeto.cli-set" => "b"}, "cli-set") ==
             "b"
  end

  test "an absent label, or a label map that is not a map, is nil" do
    assert ImageLabels.get(%{}, "cli-set") == nil
    assert ImageLabels.get(nil, "cli-set") == nil
    assert ImageLabels.get(%{"wardmast.cli-set" => "x"}, "cli-set") == nil
  end
end
