defmodule Wardmast.Release.DbImport.ConvertTest do
  use ExUnit.Case, async: true

  alias Wardmast.Release.DbImport.Convert

  @uuid "0192E6F0-1234-7ABC-8DEF-0123456789AB"

  describe "type_from_udt/1" do
    test "maps the catalogue's type names, arrays included" do
      assert Convert.type_from_udt("uuid") == {:ok, :uuid}
      assert Convert.type_from_udt("timestamp") == {:ok, :timestamp}
      assert Convert.type_from_udt("jsonb") == {:ok, :json}
      assert Convert.type_from_udt("_text") == {:ok, {:array, :text}}
      assert Convert.type_from_udt("_jsonb") == {:ok, {:array, :json}}
      assert Convert.type_from_udt("int8") == {:ok, :integer}
      assert Convert.type_from_udt("money") == :error
      assert Convert.type_from_udt("_money") == :error
    end
  end

  describe "cast/2" do
    test "nil stays nil for every type" do
      for type <- [:uuid, :timestamp, :boolean, :json, :text, :bytea, :integer, {:array, :text}],
          do: assert(Convert.cast(nil, type) == {:ok, nil})
    end

    test "uuid text becomes the 16 bytes, case-insensitively" do
      assert {:ok, bytes} = Convert.cast(@uuid, :uuid)
      assert byte_size(bytes) == 16
      assert Ecto.UUID.load!(bytes) == String.downcase(@uuid)
      assert {:error, {:invalid_uuid, "nope"}} = Convert.cast("nope", :uuid)
    end

    test "timestamps: ISO text with or without zone, to microsecond precision" do
      assert {:ok, ~N[2026-03-04 05:06:07.123456]} =
               Convert.cast("2026-03-04T05:06:07.123456", :timestamp)

      assert {:ok, ~N[2026-03-04 05:06:07.100000]} =
               Convert.cast("2026-03-04 05:06:07.1Z", :timestamp)

      assert {:ok, ~N[2026-03-04 03:06:07.000000]} =
               Convert.cast("2026-03-04T05:06:07+02:00", :timestamp)

      assert {:ok, %DateTime{time_zone: "Etc/UTC"} = dt} =
               Convert.cast("2026-03-04T05:06:07.5", :timestamptz)

      assert dt.microsecond == {500_000, 6}
      assert {:error, {:invalid_timestamp, _}} = Convert.cast("yesterday", :timestamp)

      assert {:error, {:unconvertible, :timestamp, 1_700_000_000}} =
               Convert.cast(1_700_000_000, :timestamp)
    end

    test "booleans are 0/1" do
      assert Convert.cast(0, :boolean) == {:ok, false}
      assert Convert.cast(1, :boolean) == {:ok, true}
      assert {:error, _} = Convert.cast(2, :boolean)
    end

    test "json text is decoded; a JSON null in a json column is refused" do
      assert {:ok, %{"a" => [1, 2.5]}} = Convert.cast(~s({"a":[1,2.5]}), :json)
      assert Convert.cast("null", :json) == {:error, :json_null}
      assert Convert.cast("{oops", :json) == {:error, :invalid_json}
    end

    test "text must be UTF-8 without NUL; bytea is untouched" do
      assert Convert.cast("é✓", :text) == {:ok, "é✓"}
      assert Convert.cast(<<0xFF, 0xFE>>, :text) == {:error, :invalid_utf8}
      assert Convert.cast("a\0b", :text) == {:error, :nul_byte}
      assert Convert.cast(<<0xFF, 0, 1>>, :bytea) == {:ok, <<0xFF, 0, 1>>}
    end

    test "numbers" do
      assert Convert.cast(3, :float) == {:ok, 3.0}
      assert Convert.cast(3.0, :integer) == {:ok, 3}
      assert {:error, {:not_an_integer, 3.5}} = Convert.cast(3.5, :integer)
      assert {:ok, %Decimal{}} = Convert.cast("1.25", :numeric)
    end

    test "arrays: JSON text, elements cast by the element type" do
      assert Convert.cast(~s(["a","é"]), {:array, :text}) == {:ok, ["a", "é"]}

      assert Convert.cast(~s([{"k":1},{"j":[2]}]), {:array, :json}) ==
               {:ok, [%{"k" => 1}, %{"j" => [2]}]}

      assert {:ok, [<<_::128>>]} = Convert.cast(~s(["#{@uuid}"]), {:array, :uuid})
      assert Convert.cast("[]", {:array, :text}) == {:ok, []}
      assert Convert.cast(~s({"not":"a list"}), {:array, :text}) == {:error, :invalid_json_array}
    end
  end

  describe "canonical forms" do
    test "the source form and the target form of a converted value agree" do
      cases = [
        {@uuid, :uuid},
        {"2026-03-04T05:06:07.123456", :timestamp},
        {"2026-03-04 05:06:07Z", :timestamp},
        {"2026-03-04T05:06:07.5", :timestamptz},
        {1, :boolean},
        {0, :boolean},
        {~s({"b":1,"a":[true,null,1.0,"é"]}), :json},
        {<<1, 2, 255>>, :bytea},
        {42, :integer},
        {1.5, :float},
        {2, :float},
        {"text é", :text},
        {~s(["x","y"]), {:array, :text}},
        {~s([{"k":1}]), {:array, :json}}
      ]

      for {raw, type} <- cases do
        {:ok, source} = Convert.canon_source(raw, type)
        {:ok, term} = Convert.cast(raw, type)
        assert source == Convert.canon_target(term, type), "#{inspect(raw)} as #{inspect(type)}"
      end
    end

    test "different values have different canonical forms" do
      {:ok, a} = Convert.canon_source("2026-03-04T05:06:07.123456", :timestamp)
      {:ok, b} = Convert.canon_source("2026-03-04T05:06:07.123457", :timestamp)
      refute a == b
      {:ok, c} = Convert.canon_source(~s({"a":1}), :json)
      {:ok, d} = Convert.canon_source(~s({"a":2}), :json)
      refute c == d
    end

    test "json is key-order independent and 1 equals 1.0" do
      assert Convert.canon_source(~s({"a":1,"b":2}), :json) ==
               Convert.canon_source(~s({"b":2,"a":1.0}), :json)
    end

    test "SQL NULL has no canonical text" do
      assert Convert.canon_source(nil, :uuid) == {:ok, nil}
      assert Convert.canon_target(nil, :uuid) == nil
    end
  end
end
