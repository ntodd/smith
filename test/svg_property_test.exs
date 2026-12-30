defmodule Smith.SVGPropertyTest do
  # OCEx serializes kernel calls. The grid property makes thousands of short ones,
  # and beside other geometry tests each would wait its turn until the timeout.
  use ExUnit.Case, async: false
  use ExUnitProperties
  alias Smith.{Inspection, Material, SVG}

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  if @runs < 1, do: raise("SMITH_PROPERTY_RUNS must be positive")

  @depth 0.6
  @base Material.new(:white, color: "#FFFFFF")
  @palette %{
    "red" => Material.new(:red, color: "#ED3325"),
    "blue" => Material.new(:blue, color: "#00559F"),
    "white" => :base
  }

  defp artwork(content, scale \\ 1) do
    {:ok, asset} = SVG.from_binary(~s|<svg viewBox="0 0 40 20">#{content}</svg>|)
    SVG.new(asset, bounds: :viewport, width: 40 * scale, align: {:min, :min})
  end

  defp inlay(base, svg, depth \\ @depth) do
    SVG.inlay(base, svg, name: :tile, depth: depth, base_material: @base, materials: @palette)
  end

  property "the center of a stroked circle closes at the diameter, including decimal radii" do
    check all(
            radius <- integer(2..80),
            delta <- member_of([0, -1, 1]),
            cx <- integer(10..30),
            sign <- member_of([1, -1]),
            scale <- member_of([0.5, 1.0, 2.0]),
            max_runs: @runs
          ) do
      # Hundredths on either side of the diameter exercise both branches.
      width = (20 * radius + delta) / 100

      svg =
        artwork(
          """
          <circle cx="#{cx}" cy="10" r="#{radius / 10}" transform="scale(#{sign} 1)"
                  fill="none" stroke="red" stroke-width="#{width}"/>
          """,
          scale
        )

      assert {:ok, layout} = SVG.layout(svg)
      outer = (radius / 10 + width / 2) * scale
      inner = max(0, -delta / 200) * scale
      assert_in_delta layout.report.area, :math.pi() * (outer ** 2 - inner ** 2), 1.0e-6
    end
  end

  property "a ring meeting the outer disk leaves exactly one island of each color" do
    check all(
            r <- integer(15..60),
            half_width <- integer(1..10),
            cx <- integer(10..30),
            scale <- member_of([0.5, 1.0]),
            max_runs: @runs
          ) do
      svg =
        artwork(
          """
          <circle cx="#{cx}" cy="10" r="#{(r + half_width) / 10}" fill="blue"/>
          <circle cx="#{cx}" cy="10" r="#{r / 10}" fill="none" stroke="red" stroke-width="#{half_width / 5}"/>
          """,
          scale
        )

      assert {:ok, part} = inlay(Smith.box(40, 20, 2), svg)
      regions = Map.new(part.regions, &{&1.name, &1.result.shape})
      blue = :math.pi() * ((r - half_width) * scale / 10) ** 2
      total = :math.pi() * ((r + half_width) * scale / 10) ** 2

      for {name, area} <- [{"red", total - blue}, {"blue", blue}] do
        shape = Map.fetch!(regions, name)
        assert {:ok, [_]} = OCEx.solids(shape)
        assert {:ok, volume} = OCEx.volume(shape)
        assert_in_delta volume, area * @depth, 1.0e-6
      end
    end
  end

  defp patch do
    tuple(
      {integer(0..39), integer(0..19), integer(1..30), integer(1..15),
       member_of(~w(red blue white))}
    )
  end

  property "clipped layers match an independent grid of the last paint at each cell" do
    check all(
            patches <- list_of(patch(), min_length: 1, max_length: 6),
            x0 <- member_of([0, 20]),
            max_runs: @runs
          ) do
      content =
        Enum.map_join(patches, fn {x, y, w, h, color} ->
          ~s|<rect x="#{x}" y="#{y}" width="#{w}" height="#{h}" fill="#{color}"/>|
        end)

      base = Smith.box(20, 20, 2, at: {x0, 0, 0})
      assert {:ok, p} = inlay(base, artwork(content))
      shapes = Map.new(p.regions, &{&1.name, &1.result.shape})

      # Edges lie on the integer grid. Each cell center contributes one mm².
      # Convert downward SVG Y to upward CAD Y independently of placement.
      painted =
        for x <- x0..(x0 + 19), y <- 0..19, reduce: %{} do
          cells ->
            color =
              Enum.reduce(patches, "white", fn {a, b, w, h, paint}, current ->
                if x >= a and x < a + w and y >= b and y < b + h, do: paint, else: current
              end)

            center = {x + 0.5, 19.5 - y}
            Map.update(cells, color, [center], &[center | &1])
        end

      expected = Map.put_new(painted, "white", [])
      assert map_size(shapes) == map_size(expected)

      for {name, cells} <- expected do
        shape = Map.fetch!(shapes, name)
        {:ok, v} = OCEx.volume(shape)
        backing = if name == "white", do: 20 * 20 * (2 - @depth), else: 0
        assert_in_delta v, backing + length(cells) * @depth, 1.0e-6

        # Probe every painted cell in the inlay itself. Aggregate measures
        # alone cannot distinguish two layouts with equal volumes.
        for {x, y} <- cells do
          assert {:ok, distance} = OCEx.distance_to_point(shape, {x, y, 0})
          assert_in_delta distance, 0, 1.0e-7
        end
      end

      assert {:ok, delta} = Inspection.compare(base, p)
      assert_in_delta delta.added_mm3, 0, 0.001
      assert_in_delta delta.removed_mm3, 0, 0.001
    end
  end

  property "a local recess limits the depth of a blind inlay" do
    check all(
            floor <- integer(2..18),
            x <- integer(13..26),
            delta <- member_of([0, -1, 1]),
            max_runs: @runs
          ) do
      tile = Smith.box(40, 20, 2)
      recess = Smith.box(1, 1, 2, at: {x, 10, floor / 10})
      svg = artwork(~s|<rect x="12" y="6" width="16" height="8" fill="blue"/>|)
      depth = (floor + delta) / 10
      result = inlay(Smith.cut(tile, recess), svg, depth)

      if delta < 0 do
        assert {:ok, %Smith.Part.Result{} = part} = result
        blue = Enum.find(part.regions, &(&1.name == "blue"))
        assert {:ok, volume} = OCEx.volume(blue.result.shape)
        assert_in_delta volume, 16 * 8 * depth, 1.0e-6
      else
        assert {:error, :inlay_breakthrough} = result
      end
    end
  end
end
