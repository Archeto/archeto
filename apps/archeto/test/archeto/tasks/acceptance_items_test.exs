defmodule Archeto.Tasks.AcceptanceItemsTest do
  use ExUnit.Case, async: true

  alias Archeto.Tasks.AcceptanceItems

  test "normalizes an item with a command" do
    assert {:ok, [item]} =
             AcceptanceItems.normalize([
               %{"id" => "chk-1", "text" => "t", "verify" => %{"command" => "mix test a.exs"}}
             ])

    assert item == %{
             "id" => "chk-1",
             "text" => "t",
             "verify" => %{
               "command" => "mix test a.exs",
               "cwd" => ".",
               "expect" => %{"exit" => 0, "contains" => nil},
               "timeout_s" => nil
             },
             "human" => false
           }
  end

  test "accepts atom keys" do
    assert {:ok, [%{"id" => "a", "human" => false, "verify" => nil}]} =
             AcceptanceItems.normalize([%{id: "a", text: "prose"}])
  end

  test "keeps expect and timeout_s" do
    verify = %{
      "command" => "true",
      "cwd" => "apps/api",
      "expect" => %{"exit" => 2, "contains" => "ok"},
      "timeout_s" => 120
    }

    assert {:ok, [%{"verify" => ^verify}]} =
             AcceptanceItems.normalize([%{"id" => "a", "text" => "t", "verify" => verify}])
  end

  for {name, item, fragment} <- [
        {"no id", %{"text" => "t"}, "id"},
        {"blank text", %{"id" => "a", "text" => " "}, "text"},
        {"both command and human",
         %{"id" => "a", "text" => "t", "verify" => %{"command" => "x"}, "human" => true}, "both"},
        {"blank command", %{"id" => "a", "text" => "t", "verify" => %{"command" => " "}},
         "command"},
        {"absolute cwd",
         %{"id" => "a", "text" => "t", "verify" => %{"command" => "x", "cwd" => "/etc"}}, "cwd"},
        {"escaping cwd",
         %{"id" => "a", "text" => "t", "verify" => %{"command" => "x", "cwd" => "../x"}}, "cwd"},
        {"timeout over 600",
         %{"id" => "a", "text" => "t", "verify" => %{"command" => "x", "timeout_s" => 601}},
         "timeout_s"},
        {"bad exit",
         %{
           "id" => "a",
           "text" => "t",
           "verify" => %{"command" => "x", "expect" => %{"exit" => -1}}
         }, "exit"},
        {"unknown key", %{"id" => "a", "text" => "t", "verfiy" => %{}}, "verfiy"},
        {"unknown verify key",
         %{"id" => "a", "text" => "t", "verify" => %{"command" => "x", "timeout" => 1}},
         "timeout"}
      ] do
    test "refuses #{name}" do
      assert {:error, message} = AcceptanceItems.normalize([unquote(Macro.escape(item))])
      assert message =~ unquote(fragment)
    end
  end

  test "refuses duplicate ids" do
    item = %{"id" => "a", "text" => "t"}
    assert {:error, message} = AcceptanceItems.normalize([item, item])
    assert message =~ "duplicate"
  end

  test "nil and [] are nil" do
    assert AcceptanceItems.normalize(nil) == {:ok, nil}
    assert AcceptanceItems.normalize([]) == {:ok, nil}
  end

  test "a checks file may be an array or {\"checks\": [...]}, and status fields are ignored" do
    json = ~s|{"checks": [{"id": "a", "text": "t", "status": "pass"}]}|

    assert {:ok, [%{"id" => "a"} = item], []} = AcceptanceItems.parse_file(json)
    refute Map.has_key?(item, "status")
    assert {:ok, [_], []} = AcceptanceItems.parse_file(~s|[{"id": "a", "text": "t"}]|)
  end

  test "a checks file reports duplicate ids beside the items" do
    json = ~s|[{"id": "a", "text": "t"}, {"id": "a", "text": "u"}]|
    assert {:ok, [_, _], ["a"]} = AcceptanceItems.parse_file(json)
  end

  test "a checks file that does not parse says so" do
    assert {:error, message} = AcceptanceItems.parse_file("{nope")
    assert message =~ "JSON"
    assert {:error, _} = AcceptanceItems.parse_file(~s|{"other": 1}|)
  end

  test "a checks file path is repo-relative" do
    assert AcceptanceItems.normalize_path(" plans/checks.json ") == {:ok, "plans/checks.json"}
    assert AcceptanceItems.normalize_path("./a.json") == {:ok, "a.json"}
    assert AcceptanceItems.normalize_path("") == {:ok, nil}
    assert AcceptanceItems.normalize_path(nil) == {:ok, nil}

    for bad <- ["/etc/x", "../x.json", "a/../../x", ".git/x", "-x", "a\nb", "a:b"] do
      assert {:error, _} = AcceptanceItems.normalize_path(bad), "#{inspect(bad)} was accepted"
    end
  end
end
