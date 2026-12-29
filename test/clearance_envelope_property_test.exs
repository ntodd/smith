defmodule Smith.ClearanceEnvelopePropertyTest do
  # OCEx serializes kernel calls, so concurrent geometry properties spend
  # their test timeouts waiting for each other's swept-solid booleans.
  use ExUnit.Case, async: false
  use ExUnitProperties

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  if @runs < 1, do: raise("SMITH_PROPERTY_RUNS must be positive")

  @tag timeout: 300_000
  property "larger radial allowances contain the smaller envelope all along a round handle" do
    check all(
            radius <- integer(1..6),
            distance <- integer(2..14),
            c <- integer(1..8),
            max_runs: @runs
          ) do
      handle = Smith.cylinder(radius, 10)

      [small, large] =
        for gap <- [c / 10, (c + 2) / 10] do
          opts = [direction: {3, 4, 0}, distance: distance, clearance: gap]
          assert {:ok, shape} = Smith.evaluate(Smith.clearance_envelope(handle, opts))
          assert {:ok, slice} = OCEx.section(shape.shape, {0, 0, 5}, {0, 0, 1})
          assert {:ok, area} = OCEx.area(slice)

          assert_in_delta area,
                          :math.pi() * (radius + gap) ** 2 + 2 * (radius + gap) * distance,
                          1.0e-5

          shape.shape
        end

      assert {:ok, source} = Smith.evaluate(handle)
      assert {:ok, allowed} = OCEx.offset(source.shape, c / 10, join: :arc)

      for t <- [0, 0.5, 1] do
        assert {:ok, pose} =
                 OCEx.translate(allowed, {distance * 3 * t / 5, distance * 4 * t / 5, 0})

        assert {:ok, missed} = OCEx.cut(pose, small)
        assert {:ok, amount} = OCEx.volume(missed)
        assert_in_delta amount, 0, 1.0e-7
      end

      assert {:ok, outside} = OCEx.cut(small, large)
      assert {:ok, volume} = OCEx.volume(outside)
      assert_in_delta volume, 0, 1.0e-7
    end
  end

  property "oblique box sweeps add exactly the projected area times the pull distance" do
    check all(
            a <- integer(1..6),
            b <- integer(1..6),
            c <- integer(1..6),
            {x, y, z} <- member_of([{-3, 4, 0}, {0, -4, -3}, {2, -6, 3}, {-2, 3, 6}]),
            scale <- member_of([1.0e-200, 1, 1.0e200]),
            distance <- integer(8..24),
            max_runs: @runs
          ) do
      direction = {x * scale, y * scale, z * scale}
      tool = Smith.box(a, b, c, at: {9, -5, 3})
      model = Smith.clearance_envelope(tool, direction: direction, distance: distance)
      assert {:ok, result} = Smith.evaluate(model)
      assert {:ok, volume} = OCEx.volume(result.shape)
      norm = :math.sqrt(x * x + y * y + z * z)
      area = (abs(x) * b * c + abs(y) * a * c + abs(z) * a * b) / norm
      assert_in_delta volume, a * b * c + area * distance, 1.0e-5
      assert {:ok, {lo, hi}} = OCEx.bounds(result.shape)

      for {i, start, size, component} <- [{0, 9, a, x}, {1, -5, b, y}, {2, 3, c, z}] do
        delta = component * distance / norm
        assert_in_delta elem(lo, i), start + min(0, delta), 1.0e-6
        assert_in_delta elem(hi, i), start + size + max(0, delta), 1.0e-6
      end
    end
  end
end
