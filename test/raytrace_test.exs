defmodule Smith.RaytraceTest do
  use ExUnit.Case
  alias Smith.{Material, Part, Plane, Render}

  test "raster stays the default, including bytes, edges and clipping" do
    for opts <- [[], [edges: true, clip: {Plane.xy(), :positive}]] do
      model = Smith.box(3, 5, 7)
      assert {:ok, raster} = Render.png(model, opts)
      assert {:ok, ^raster} = Render.png(model, [renderer: :raster] ++ opts)
      refute raster =~ "renderer"
    end
  end

  test "unsupported studio requests fail explicitly before starting a worker" do
    model = Smith.box(1, 1, 1)

    for opts <- [
          [renderer: :other],
          [quality: :draft],
          [renderer: :raytrace, quality: :preview],
          [renderer: :raytrace, timeout: -1],
          [renderer: :raytrace, quality: :final, width: 1500, height: 1000]
        ] do
      assert {:error, :invalid_options} = Render.png(model, opts)
    end

    assert {:error, :unsupported_edges} = Render.png(model, renderer: :raytrace, edges: true)

    assert {:error, :unsupported_clip} =
             Render.png(model, renderer: :raytrace, clip: {Plane.xy(), :positive})

    {:ok, line} = OCEx.edge({0, 0, 0}, {1, 0, 0})
    assert {:error, :unsupported_wire} = Render.png(line, renderer: :raytrace)

    assert {:error, :unsupported_wire} =
             Render.png([{model, {0, 1, 2}}, {line, {4, 5, 6}}], renderer: :raytrace)
  end

  @tag :tmp_dir
  test "four materials retain their regions, orientation, depth and color in both presets", %{
    tmp_dir: tmp
  } do
    plate = Smith.box(12, 6, 1, at: {-6, -3, 0})
    caps = [{-4, :red, "#F02024"}, {0, :green, "#10CD35"}, {4, :blue, "#204BEB"}]

    part =
      Part.new(:keys)
      |> Part.region(:base, plate, material: Material.new("Ivory Ω", color: "#E0C686"))

    part =
      Enum.reduce(caps, part, fn {x, name, color}, acc ->
        Part.region(acc, name, Smith.box(2, 2, 2, at: {x - 1, -1, 1}),
          material: Material.new(name, color: color)
        )
      end)

    assert {:ok, result} = Smith.evaluate(part)

    for quality <- [:draft, :final] do
      opts = [renderer: :raytrace, quality: quality, view: :top, width: 180, height: 120]
      assert {:ok, png} = Render.png(result, opts)
      {raw, meta} = decode(png)
      assert meta["revision"] == result.revision
      assert meta["revisions"] == Enum.map(result.regions, & &1.result.revision)
      assert get_in(hd(meta["regions"]), ["material", "id"]) == "Ivory Ω"

      assert meta["view"] == "top" and meta["quality"] == to_string(quality) and
               meta["renderer"] == "raytrace"

      for {x, channel} <- [{37, 0}, {90, 1}, {143, 2}] do
        color = pixel(raw, 180, x, 60)
        for i <- 0..2, i != channel, do: assert(elem(color, channel) > elem(color, i) + 60)
      end

      path = Path.join(tmp, "keys.png")
      assert {:ok, ^path} = Render.write(part, path, opts)
      assert File.read!(path) == png
      assert {:ok, back} = Render.png(result, Keyword.put(opts, :view, :bottom))
      {back, _} = decode(back)
      assert {r, g, b} = pixel(back, 180, 90, 60)
      assert r > g and g > b
    end
  end

  test "ray-traced silhouettes use the raster fit on all principal views and an offset plane" do
    box = Smith.box(11, 7, 5, at: {100, 3, 8})

    for view <- [
          :isometric,
          :front,
          :back,
          :top,
          :bottom,
          :left,
          :right,
          Plane.new(normal: {3, 2, 4}, origin: {30, 50, -27})
        ] do
      opts = [width: 127, height: 94, view: view, color: {208, 30, 30}]
      assert {:ok, raster} = Render.png(box, opts)
      assert {:ok, ray} = Render.png(box, [renderer: :raytrace] ++ opts)
      for {a, b} <- Enum.zip(bounds(raster), bounds(ray)), do: assert_in_delta(a, b, 1)
    end
  end

  defp bounds(png) do
    {raw, _} = decode(png)

    points =
      for y <- 0..93, x <- 0..126, {r, g, _} = pixel(raw, 127, x, y), r > g + 40, do: {x, y}

    for i <- 0..1, f <- [&Enum.min/1, &Enum.max/1], do: f.(Enum.map(points, &elem(&1, i)))
  end

  defp pixel(data, w, x, y),
    do:
      binary_part(data, (3 * w + 1) * y + 1 + 3 * x, 3)
      |> :binary.bin_to_list()
      |> List.to_tuple()

  defp decode(<<_::binary-size(8), rest::binary>>) do
    chunks =
      for <<n::32, k::binary-size(4), data::binary-size(n), _::32 <- rest>>,
        into: %{},
        do: {k, data}

    meta =
      case chunks do
        %{"iTXt" => <<"Smith", 0, 0, 0, 0, 0, m::binary>>} -> m
        %{"tEXt" => <<"Smith", 0, m::binary>>} -> m
      end

    {:zlib.uncompress(chunks["IDAT"]), JSON.decode!(meta)}
  end
end
