defmodule Smith.PocketPropertyTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  if @runs < 1, do: raise("SMITH_PROPERTY_RUNS must be positive")

  property "a tilted box pull widens linearly up to the seated top and translates thereafter" do
    check all(
            {dx, dz} <- member_of([{3, 4}, {-3, 4}, {4, 3}, {-4, 3}]),
            z <- integer(-20..20),
            floor <- integer(1..5),
            wall <- integer(1..4),
            width <- integer(2..6),
            height <- integer(1..4),
            rise <- integer(5..12),
            max_runs: @runs
          ) do
      slope = abs(dx) / dz
      run = slope * rise
      left = if dx > 0, do: 2 * wall, else: wall + run
      length = width + 3 * wall + run
      breadth = 4 + 4 * wall
      stock = Smith.box(length, breadth, floor + rise, at: {-left, -2 * wall, z})
      tool = Smith.box(width, 4, height, at: {0, 0, z + floor})

      pocket =
        Smith.pocket(stock, tool,
          direction: {dx, 0, dz},
          minimum_floor: floor,
          minimum_wall: wall
        )

      removed = 4 * (width * rise + slope * height * (rise - height / 2))
      assert_volume(pocket, length * breadth * (floor + rise) - removed)
    end
  end

  property "a round pin leaves a flat central floor joined to the bore by a quarter circle" do
    check all(
            radius <- integer(1..5),
            depth <- integer(4..10),
            floor <- integer(1..5),
            clearance <- member_of([0.125, 0.25, 0.5, 0.75]),
            max_runs: @runs
          ) do
      stock = Smith.box(18, 16, floor + depth)
      pin = Smith.cylinder(radius, 2, at: {9, 8, floor})
      pocket = Smith.pocket(stock, pin, clearance: clearance, minimum_floor: floor - clearance)

      # Below the seated pin the bore radius at depth t is r + sqrt(c² - t²).
      pi = :math.pi()
      bore = pi * (radius + clearance) ** 2 * depth
      base = pi * clearance * (radius ** 2 + pi * radius * clearance / 2 + 2 * clearance ** 2 / 3)
      assert_volume(pocket, 18 * 16 * (floor + depth) - bore - base)
    end
  end

  defp assert_volume(recipe, expected) do
    assert {:ok, result} = Smith.evaluate(recipe)
    assert {:ok, true} = OCEx.valid?(result.shape)
    assert {:ok, volume} = OCEx.volume(result.shape)
    assert_in_delta volume, expected, 1.0e-5
  end
end
