# Draws the macOS iconset from the brand SVGs, in the shape macOS expects: a
# rounded-rect body of 824 units on a 1024 canvas, transparent around it.
# The brand kit's tiles are full-bleed squares, which Linux and Windows keep.
#
#     elixir desktop/scripts/gen-macos-icons.exs [out_dir]
#
# Default out_dir: desktop/src-tauri/icons/macos. No dependencies. Run it after
# any change to the mark; a test in brand_assets_test.exs compares the pixels.
defmodule MacosIcons do
  @root Path.expand("../..", __DIR__)
  @static Path.join(@root, "apps/archeto_web/priv/static")

  # {file, side in pixels}
  @icons [
    {"16x16.png", 16},
    {"16x16@2x.png", 32},
    {"32x32.png", 32},
    {"32x32@2x.png", 64},
    {"128x128.png", 128},
    {"128x128@2x.png", 256},
    {"256x256.png", 256},
    {"256x256@2x.png", 512},
    {"icon.png", 512},
    {"512x512@2x.png", 1024}
  ]

  # Apple's icon grid, in units of a 1024 canvas.
  @canvas 1024
  @body 824
  @radius 185.4
  # Sample rows per pixel; coverage along a row is exact.
  @samples 16

  def run(out_dir) do
    File.mkdir_p!(out_dir)
    full = full_tile()
    small = small_tile()

    @icons
    |> Task.async_stream(
      fn {name, size} ->
        tile = if size == 16, do: small, else: full
        File.write!(Path.join(out_dir, name), png(size, render(tile, size)))
      end,
      timeout: :infinity
    )
    |> Stream.run()
  end

  # archeto-icon.svg: a `size`-unit square tile with the placed mark.
  defp full_tile do
    svg = File.read!(Path.join(@static, "brand/archeto-icon.svg"))

    [_, size, bg, tx, ty, scale, fg, paths] =
      Regex.run(
        ~r/<rect width="(\d+)" height="\d+" fill="#(\w{6})"\/><g transform="translate\(([\d.]+) ([\d.]+)\) scale\(([\d.]+)\)" fill="#(\w{6})">(.*?)<\/g>/s,
        svg
      )

    {tx, ty, scale} = {number(tx), number(ty), number(scale)}

    shapes =
      for shape <- paths(paths), do: for({x, y} <- shape, do: {tx + x * scale, ty + y * scale})

    %{size: number(size), bg: rgb(bg), fg: rgb(fg), shapes: shapes}
  end

  # The 16px drawing (wider gaps, snapped to the grid) lives in favicon.svg.
  defp small_tile do
    svg = File.read!(Path.join(@static, "favicon.svg"))
    [_, size, bg] = Regex.run(~r/<rect width="(\d+)" height="\d+" fill="#(\w{6})"/, svg)
    [_, fg, paths] = Regex.run(~r/<g class="s" fill="#(\w{6})">(.*?)<\/g>/s, svg)
    %{size: number(size), bg: rgb(bg), fg: rgb(fg), shapes: paths(paths)}
  end

  # Only the M, H, L and Z commands the mark uses.
  defp paths(markup) do
    for [_, d] <- Regex.scan(~r/ d="([^"]+)"/, markup) do
      ~r/([A-Za-z])([^A-Za-z]*)/
      |> Regex.scan(d)
      |> Enum.reduce([], fn [_, command, args], points ->
        case {command, args |> String.split() |> Enum.map(&number/1)} do
          {c, [x, y]} when c in ["M", "L"] -> [{x, y} | points]
          {"H", [x]} -> [{x, elem(hd(points), 1)} | points]
          {"Z", []} -> points
        end
      end)
      |> Enum.reverse()
    end
  end

  defp number(s) do
    {n, ""} = Float.parse(s)
    n
  end

  defp rgb(hex), do: :binary.bin_to_list(Base.decode16!(hex, case: :mixed))

  # RGBA rows, each prefixed with PNG filter byte 0.
  defp render(tile, size) do
    unit = size / @canvas
    low = (@canvas - @body) / 2 * unit
    high = size - low
    radius = @radius * unit
    fit = @body * unit / tile.size
    shapes = for s <- tile.shapes, do: for({x, y} <- s, do: {low + x * fit, low + y * fit})

    for py <- 0..(size - 1), into: <<>> do
      rows =
        for i <- 0..(@samples - 1) do
          y = py + (i + 0.5) / @samples
          {body_span(y, low, high, radius), Enum.flat_map(shapes, &spans(&1, y))}
        end

      pixels =
        for px <- 0..(size - 1), into: <<>> do
          {body, mark} =
            Enum.reduce(rows, {0.0, 0.0}, fn {body_spans, mark_spans}, {body, mark} ->
              {body + covered(body_spans, px), mark + covered(mark_spans, px)}
            end)

          pixel(tile, body / @samples, mark / @samples)
        end

      <<0, pixels::binary>>
    end
  end

  defp pixel(_tile, body, _mark) when body <= 0.0, do: <<0, 0, 0, 0>>

  defp pixel(%{bg: bg, fg: fg}, body, mark) do
    share = min(mark / body, 1.0)
    colour = Enum.zip_with(bg, fg, fn b, f -> round(b + (f - b) * share) end)
    :binary.list_to_bin(colour ++ [min(round(body * 255), 255)])
  end

  # Where the rounded square is filled along the row at `y`.
  defp body_span(y, low, high, _radius) when y < low or y > high, do: []

  defp body_span(y, low, high, radius) do
    into_corner = max(max(low + radius - y, y - (high - radius)), 0.0)
    inset = radius - :math.sqrt(radius * radius - into_corner * into_corner)
    [{low + inset, high - inset}]
  end

  # Even-odd crossings of one polygon with the row at `y`, as filled spans.
  defp spans(polygon, y) do
    polygon
    |> Enum.zip(tl(polygon) ++ [hd(polygon)])
    |> Enum.filter(fn {{_, y1}, {_, y2}} -> y1 > y != y2 > y end)
    |> Enum.map(fn {{x1, y1}, {x2, y2}} -> x1 + (y - y1) / (y2 - y1) * (x2 - x1) end)
    |> Enum.sort()
    |> Enum.chunk_every(2)
    |> Enum.map(&List.to_tuple/1)
  end

  defp covered(spans, px) do
    Enum.reduce(spans, 0.0, fn {a, b}, sum -> sum + max(min(b, px + 1) - max(a, px), 0) end)
  end

  defp png(size, rows) do
    IO.iodata_to_binary([
      <<137, "PNG", 13, 10, 26, 10>>,
      chunk("IHDR", <<size::32, size::32, 8, 6, 0, 0, 0>>),
      chunk("IDAT", :zlib.compress(rows)),
      chunk("IEND", <<>>)
    ])
  end

  defp chunk(type, data) do
    [<<byte_size(data)::32>>, type, data, <<:erlang.crc32([type, data])::32>>]
  end
end

default = Path.expand("../src-tauri/icons/macos", __DIR__)
MacosIcons.run(List.first(System.argv(), default))
