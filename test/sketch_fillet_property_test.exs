defmodule Smith.SketchFilletPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Smith.Sketch

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  if @runs < 1, do: raise("SMITH_PROPERTY_RUNS must be positive")

  property "V notches conserve the signed area of circular rounds in either winding" do
    check all(
            half <- integer(4..20),
            depth <- integer(2..20),
            radius <- integer(1..15),
            shift <- integer(0..6),
            max_runs: @runs
          ) do
      r = radius / 10
      w = 2 * half + 16
      h = depth + 8
      x = half + 8
      outline = [{0, 0}, {w, 0}, {w, h}, {x + half, h}, {x, 8}, {8, h}, {0, h}]
      {a, b} = Enum.split(outline, shift)
      points = b ++ a

      # The signed circular sectors sum to pi*r². The two shoulder trims
      # subtract triangular area, while the notch trim adds it back.
      slope = :math.sqrt(half * half + depth * depth)
      shoulder = depth / (slope + half)
      expected = w * h - half * depth - r * r * (4 + 2 * shoulder - depth / half - :math.pi())

      for polygon <- [points, Enum.reverse(points)] do
        sketch = Sketch.polygon(polygon) |> Sketch.fillet(radius: r)
        assert {:ok, face} = Smith.evaluate(sketch)
        assert {:ok, area} = OCEx.area(face.shape)
        assert_in_delta area, expected, 1.0e-6
      end
    end
  end

  property "a convex and reflex pair must leave a straight edge longer than native tolerance" do
    check all(
            scale <- integer(1..100),
            reverse <- boolean(),
            max_runs: @runs
          ) do
      r = scale / 10

      for spare <- [-0.01, 0.0, 5.0e-8, 0.001] do
        x = 6 * r + spare
        points = [{0, 0}, {x, 0}, {x, 4 * r}, {4 * r, 4 * r}, {4 * r, 8 * r}, {0, 8 * r}]
        polygon = if reverse, do: Enum.reverse(points), else: points
        sketch = Sketch.polygon(polygon) |> Sketch.fillet(radius: r)

        if spare > 1.0e-7 do
          assert {:ok, face} = Smith.evaluate(sketch)
          assert {:ok, edges} = Smith.edges(face, Smith.Selector.type(:line))
          lengths = for edge <- edges, {:ok, length} = OCEx.length(edge), do: length
          assert_in_delta Enum.min(lengths), spare, 1.0e-7
        else
          assert {:error, %Smith.Error{reason: :invalid_fillet}} = Smith.evaluate(sketch)
        end
      end
    end
  end
end
