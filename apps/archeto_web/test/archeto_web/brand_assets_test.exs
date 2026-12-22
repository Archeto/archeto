defmodule ArchetoWeb.BrandAssetsTest do
  use ExUnit.Case, async: true

  @brand Path.expand("../../priv/static/brand", __DIR__)

  test "README lists every brand file" do
    readme = File.read!(Path.join(@brand, "README.md"))

    for f <-
          ~w(archeto-mark.svg archeto-wordmark-light.svg archeto-wordmark-dark.svg favicon.ico) do
      assert File.exists?(Path.join(@brand, f)), f
      assert readme =~ f
    end
  end

  test "PNG sizes are real PNGs of the stated dimensions" do
    for s <- [16, 32, 48, 64, 128, 256, 512, 1024] do
      <<137, "PNG", 13, 10, 26, 10, _len::32, "IHDR", w::32, h::32, _::binary>> =
        File.read!(Path.join(@brand, "png/archeto-mark-#{s}.png"))

      assert {w, h} == {s, s}
    end
  end

  test "favicon.ico holds 16/32/48/64 images" do
    <<0::16-little, 1::16-little, n::16-little, entries::binary>> =
      File.read!(Path.join(@brand, "favicon.ico"))

    sizes = for <<w, _h, _::binary-size(14) <- binary_part(entries, 0, n * 16)>>, do: w
    assert sizes == [16, 32, 48, 64]
  end

  test "static paths serve the brand directory" do
    assert "brand" in ArchetoWeb.static_paths()
  end

  test "brand SVGs carry no legacy name" do
    for f <- Path.wildcard(Path.join(@brand, "*.{svg,md}")) do
      refute File.read!(f) =~ ~r/arbiter/i, f
    end
  end

  @tauri Path.expand("../../../../desktop/src-tauri", __DIR__)

  # The full macOS iconset, so Tauri's generated .icns has every slot.
  # {desktop icon file, brand raster size}
  @desktop_icons [
    {"32x32.png", 32},
    {"16x16.png", 16},
    {"16x16@2x.png", 32},
    {"32x32@2x.png", 64},
    {"128x128.png", 128},
    {"128x128@2x.png", 256},
    {"256x256.png", 256},
    {"256x256@2x.png", 512},
    {"icon.png", 512},
    {"512x512@2x.png", 1024}
  ]

  test "desktop app icons are the brand rasters, as RGBA (Tauri requires it)" do
    for {name, size} <- @desktop_icons do
      {w, h, color_type, pixels} = decode_png(Path.join(@tauri, "icons/" <> name))
      {_, _, _, brand} = decode_png(Path.join(@brand, "png/archeto-mark-#{size}.png"))

      assert {w, h, color_type} == {size, size, 6}, name
      assert pixels == brand, name
    end
  end

  test "the Tauri bundle config lists exactly those icons, 32x32 (the window icon) first" do
    %{"bundle" => %{"icon" => listed}} =
      @tauri |> Path.join("tauri.conf.json") |> File.read!() |> Jason.decode!()

    assert listed == Enum.map(@desktop_icons, fn {name, _} -> "icons/" <> name end)
  end

  @generator Path.expand("../../../../desktop/scripts/gen-macos-icons.exs", __DIR__)

  test "macOS icons are a rounded body of 824/1024 with transparent margins" do
    for {name, size} <- @desktop_icons do
      {w, h, color_type, pixels} = decode_png(Path.join(@tauri, "icons/macos/" <> name))
      assert {w, h, color_type} == {size, size, 6}, name

      alpha = fn x, y -> :binary.at(pixels, (y * size + x) * 4 + 3) end
      mid = div(size, 2)
      # 100/1024 of clear space on each side (whole pixels only).
      margin = div(size * 100, 1024)

      for i <- 0..(size - 1), m <- Enum.to_list(0..(margin - 1)//1) do
        for {x, y} <- [{i, m}, {i, size - 1 - m}, {m, i}, {size - 1 - m, i}] do
          assert alpha.(x, y) == 0, "#{name}: margin at #{x},#{y}"
        end
      end

      assert alpha.(mid, margin + 1) == 255, "#{name}: body reaches the top edge"
      assert alpha.(margin + 1, mid) == 255, "#{name}: body reaches the left edge"
      assert alpha.(margin, margin) < 128, "#{name}: rounded corner"
    end
  end

  @tag :tmp_dir
  test "the committed macOS icons are what the generator draws", %{tmp_dir: tmp} do
    {out, status} = System.cmd("elixir", [@generator, tmp], stderr_to_stdout: true)
    assert status == 0, out

    for {name, _size} <- @desktop_icons do
      assert decode_png(Path.join(tmp, name)) ==
               decode_png(Path.join(@tauri, "icons/macos/" <> name)),
             name
    end
  end

  test "the macOS bundle config swaps in the margined set, same slots and order" do
    %{"bundle" => %{"icon" => listed}} =
      @tauri |> Path.join("tauri.macos.conf.json") |> File.read!() |> Jason.decode!()

    assert listed == Enum.map(@desktop_icons, fn {name, _} -> "icons/macos/" <> name end)
  end

  # Just enough PNG: 8-bit, non-interlaced RGB or RGBA, returned as RGBA.
  defp decode_png(path) do
    <<137, "PNG", 13, 10, 26, 10, chunks::binary>> = File.read!(path)
    chunks = chunks(chunks)
    <<w::32, h::32, 8, color_type, 0, 0, 0>> = chunks |> List.keyfind!("IHDR", 0) |> elem(1)
    data = for {"IDAT", d} <- chunks, into: <<>>, do: d
    bpp = %{2 => 3, 6 => 4}[color_type]
    rows = unfilter(:zlib.uncompress(data), w * bpp, bpp, List.duplicate(0, w * bpp))

    pixels =
      for row <- rows, px <- Enum.chunk_every(row, bpp), into: <<>> do
        :binary.list_to_bin(if bpp == 3, do: px ++ [255], else: px)
      end

    {w, h, color_type, pixels}
  end

  defp chunks(<<len::32, type::binary-4, data::binary-size(len), _crc::32, rest::binary>>),
    do: [{type, data} | chunks(rest)]

  defp chunks(<<>>), do: []

  defp unfilter(<<>>, _stride, _bpp, _prior), do: []

  defp unfilter(data, stride, bpp, prior) do
    <<filter, line::binary-size(^stride), rest::binary>> = data
    zeros = List.duplicate(0, bpp)

    {row, _, _} =
      Enum.zip_reduce(:binary.bin_to_list(line), prior, {[], zeros, zeros}, fn
        x, b, {acc, left, up_left} ->
          a = hd(left)
          v = rem(x + predict(filter, a, b, hd(up_left)), 256)
          {[v | acc], tl(left) ++ [v], tl(up_left) ++ [b]}
      end)

    row = Enum.reverse(row)
    [row | unfilter(rest, stride, bpp, row)]
  end

  defp predict(0, _a, _b, _c), do: 0
  defp predict(1, a, _b, _c), do: a
  defp predict(2, _a, b, _c), do: b
  defp predict(3, a, b, _c), do: div(a + b, 2)

  defp predict(4, a, b, c) do
    p = a + b - c
    Enum.min_by([a, b, c], &abs(p - &1))
  end
end
