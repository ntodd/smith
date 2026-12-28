defmodule Smith.RaytraceTest do
  use ExUnit.Case
  alias Smith.{Plane, Render}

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
          [renderer: :raytrace, threads: 0],
          [renderer: :raytrace, threads: 9],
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

  test "empty Boolean results are distinct from wires, even without the helper" do
    box = Smith.box(4, 5, 2)
    {:ok, change} = Smith.Inspection.compare(box, box)

    for renderer <- [:raster, :raytrace] do
      assert {:error, :empty_shape} = Render.png(change.added, renderer: renderer)
      assert {:error, :empty_shape} = Render.png([], renderer: renderer)
    end
  end

  unless Code.ensure_loaded?(OCEx.Raytrace) do
    @tag :tmp_dir
    test "a missing helper cannot silently substitute a raster or overwrite a file", %{
      tmp_dir: tmp
    } do
      path = Path.join(tmp, "previous.png")
      File.write!(path, "previous")
      model = Smith.box(2, 2, 2)
      assert {:error, :renderer_unavailable} = Render.png(model, renderer: :raytrace)
      assert {:error, :renderer_unavailable} = Render.write(model, path, renderer: :raytrace)
      assert File.read!(path) == "previous"
    end
  end
end

defmodule Smith.StudioIntegrationTest do
  use ExUnit.Case
  use ExUnitProperties
  alias Smith.{Material, Part, Plane, Render}

  unless Code.ensure_loaded?(OCEx.Raytrace) or System.get_env("SMITH_REQUIRE_RAYTRACE") == "1" do
    @moduletag skip: "requires an OCEx build containing the ray tracer"
  end

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "16"))
  if @runs < 1, do: raise("SMITH_PROPERTY_RUNS must be positive")

  property "the fitted border follows the raster camera across translated boxes" do
    check all(
            w <- integer(3..18),
            h <- integer(3..18),
            d <- integer(3..18),
            offset <- integer(-1000..1000),
            view <- member_of([:front, :back, :top, :bottom, :left, :right]),
            max_runs: @runs
          ) do
      box = Smith.box(w, h, d, at: {offset, -offset, 2 * offset})
      compare_bounds(box, view)
    end
  end

  test "empty comparison layers keep their revision without changing the visible geometry" do
    base = Smith.box(12, 8, 2)
    {:ok, drilled} = base |> Smith.cut(Smith.cylinder(1, 4, at: {4, 4, -1})) |> Smith.evaluate()
    {:ok, change} = Smith.Inspection.compare(base, drilled)
    assert change.added_mm3 == 0.0
    visible = [{drilled, {130, 150, 170}}, {change.removed, {210, 55, 45}}]
    layers = visible ++ [{change.added, {45, 170, 90}}]
    opts = [renderer: :raytrace, width: 96, height: 80, view: :top]
    assert {:ok, reference} = Render.png(visible, opts)
    assert {:ok, png} = Render.png(layers, opts)
    {raw, metadata} = decode(png)
    assert raw == elem(decode(reference), 0)
    assert metadata["revisions"] == Enum.map(layers, fn {result, _} -> result.revision end)
  end

  @tag :tmp_dir
  test "a timed-out worker leaves the existing preview intact", %{tmp_dir: tmp} do
    path = Path.join(tmp, "previous.png")
    File.write!(path, "previous")

    assert {:error, :render_timeout} =
             Render.write(Smith.box(1, 2, 3), path,
               renderer: :raytrace,
               width: 1024,
               height: 1024,
               threads: 1,
               quality: :final,
               timeout: 5
             )

    assert File.read!(path) == "previous"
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
      assert {:ok, png} = Render.png(result, [threads: 1] ++ opts)
      assert {:ok, ^png} = Render.png(result, [threads: 4] ++ opts)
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

      # On the base just beside a cap, visibility drops toward the contact.
      total = fn x -> Enum.sum(for y <- 53..66, do: elem(pixel(raw, 180, x, y), 0)) end
      assert total.(75) < total.(64)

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
      compare_bounds(box, view)
    end
  end

  defp compare_bounds(box, view) do
    opts = [width: 127, height: 94, view: view, color: {208, 30, 30}]
    assert {:ok, raster} = Render.png(box, opts)
    assert {:ok, ray} = Render.png(box, [renderer: :raytrace] ++ opts)
    for {a, b} <- Enum.zip(bounds(raster), bounds(ray)), do: assert_in_delta(a, b, 1)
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
