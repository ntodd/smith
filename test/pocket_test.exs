defmodule Smith.PocketTest do
  use ExUnit.Case, async: false
  alias Smith.{Plane, Sketch}

  defp result(recipe) do
    assert {:ok, result} = Smith.evaluate(recipe)
    assert {:ok, true} = OCEx.valid?(result.shape)
    result
  end

  defp volume(recipe, expected) do
    body = result(recipe)
    assert {:ok, actual} = OCEx.volume(body.shape)
    assert_in_delta actual, expected, 1.0e-6
    body
  end

  defp section_area(body, plane, expected) do
    section = body |> Smith.from_result() |> Smith.section(plane) |> result()
    assert {:ok, area} = OCEx.area(section.shape)
    assert_in_delta area, expected, 1.0e-6
  end

  defp gap(body, point, expected) do
    assert {:ok, distance} = OCEx.distance_to_point(body.shape, point)
    assert_in_delta distance, expected, 1.0e-6
  end

  defp fails(recipe, reason, step \\ 2) do
    assert {:error, %Smith.Error{operation: :pocket, step: ^step, reason: ^reason}} =
             Smith.evaluate(recipe)
  end

  test "a wide foot clears the narrow neck all the way out and retains a continuous floor" do
    stock = Smith.box(24, 16, 12)

    reference =
      Smith.box(10, 6, 2, at: {7, 5, 3})
      |> Smith.fuse(Smith.box(4, 6, 9, at: {10, 5, 5}))

    recipe = Smith.pocket(stock, reference, [])
    assert %Smith.Model{} = recipe
    body = volume(recipe, 24 * 16 * 12 - 10 * 6 * 9)
    section_area(body, Plane.xy(z: 2.99), 24 * 16)
    section_area(body, Plane.xy(z: 3.01), 24 * 16 - 10 * 6)
    section_area(body, Plane.xy(z: 11), 24 * 16 - 10 * 6)
    section_area(body, Plane.xz(y: 8), 24 * 12 - 10 * 9)
    volume(stock, 24 * 16 * 12)
  end

  test "a side opening makes the opposite end the floor and the top a wall" do
    stock = Smith.box(20, 14, 10)
    tool = Smith.box(3, 4, 4, at: {6, 4, 3})
    opening = Plane.yz(x: 20)

    stock
    |> Smith.pocket(tool, opening: opening, minimum_floor: 6, minimum_wall: 3)
    |> volume(20 * 14 * 10 - 14 * 4 * 4)

    stock |> Smith.pocket(tool, opening: opening, minimum_wall: 3.01) |> fails(:insufficient_wall)
  end

  test "an inclined opening follows the actual support plane rather than a world bound" do
    base = Plane.new(normal: {3, 0, 4})
    seat = Plane.new(normal: {3, 0, 4}, origin: {1.8, 0, 2.4})
    opening = Plane.new(normal: {3, 0, 4}, origin: {6, 0, 8})
    stock = Sketch.rectangle(20, 16, on: base) |> Smith.extrude(10)
    tool = Sketch.rectangle(6, 4, on: seat) |> Smith.extrude(2)

    stock
    |> Smith.pocket(tool, opening: opening, minimum_floor: 3, minimum_wall: 6)
    |> volume(20 * 16 * 10 - 6 * 4 * 7)
  end

  test "oblique extraction allows normal clearance, including where the path reaches the rim" do
    stock = Smith.box(18, 16, 12)
    tool = Smith.box(4, 4, 2, at: {4, 6, 3})
    opts = [removal_direction: {3, 0, 4}, clearance: 0.5]

    # Leading wall x = 8 + 3/4 (z - 3). A 0.5 mm normal offset adds 0.625 mm in X.
    wall = 18 - (8 + 9 * 3 / 4 + 0.625)

    body =
      stock |> Smith.pocket(tool, opts ++ [minimum_wall: wall, minimum_floor: 2.5]) |> result()

    gap(body, {12.5, 8, 9}, 0.5)
    gap(body, {6, 8, 3}, 0.5)

    stock |> Smith.pocket(tool, opts ++ [minimum_wall: wall + 0.01]) |> fails(:insufficient_wall)
    stock |> Smith.pocket(tool, opts ++ [minimum_floor: 2.51]) |> fails(:insufficient_floor)
  end

  test "draft opens toward the mouth from the seated bottom" do
    stock = Smith.box(20, 16, 12)
    tool = Smith.box(6, 4, 2, at: {7, 6, 3})
    body = stock |> Smith.pocket(tool, draft: 5) |> result()

    for z <- [4, 11] do
      growth = 2 * (z - 3) * :math.tan(5 * :math.pi() / 180)
      section_area(body, Plane.xy(z: z), 20 * 16 - (6 + growth) * (4 + growth))
    end
  end

  test "named references keep their own radial and bottom allowances across label types" do
    stock = Smith.box(24, 16, 12)
    pin = result(Smith.cylinder(2, 3, at: {18, 8, 5}))
    tools = %{"pin" => pin, tab: Smith.box(4, 4, 2, at: {4, 6, 4})}
    body = stock |> Smith.pocket(tools, clearance: %{"tab" => 0.5, pin: 0.25}) |> result()
    gap(body, {18, 8, 10}, 2.25)
    gap(body, {18, 8, 5}, 0.25)
    gap(body, {6, 8, 10}, 2.5)
    gap(body, {6, 8, 4}, 0.5)
  end

  test "the closest rear face can be the edge of a recess outside the footprint" do
    stock = Smith.box(30, 20, 12) |> Smith.cut(Smith.box(5, 8, 4, at: {5, 6, -1}))
    tool = Smith.box(4, 4, 2, at: {14, 8, 6})

    # From (14, 8, 6) to the underside recess at (10, 8, 3), not to the base at Z=0.
    stock |> Smith.pocket(tool, minimum_floor: 5) |> volume(30 * 20 * 12 - 5 * 8 * 3 - 4 * 4 * 6)
    stock |> Smith.pocket(tool, minimum_floor: 5.01) |> fails(:insufficient_floor, 3)
  end

  test "a curved underside recess can limit the floor away from the base plane" do
    stock = Smith.box(20, 20, 12) |> Smith.cut(Smith.sphere(4, at: {10, 10, 0}))
    tool = Smith.box(2, 2, 2, at: {9, 9, 5})
    stock |> Smith.pocket(tool, minimum_floor: 1) |> result()
    stock |> Smith.pocket(tool, minimum_floor: 2) |> fails(:insufficient_floor, 3)
  end

  test "an existing internal void splits the removed material but not the path" do
    stock = Smith.box(20, 16, 12) |> Smith.cut(Smith.box(8, 8, 2, at: {6, 4, 5}))
    tool = Smith.box(4, 4, 1, at: {8, 6, 3})
    stock |> Smith.pocket(tool) |> volume(20 * 16 * 12 - 8 * 8 * 2 - 4 * 4 * 7)
  end

  test "a downwards pull uses the lower support face and preserves the ceiling" do
    stock = Smith.box(18, 16, 12)
    tool = Smith.box(4, 4, 2, at: {7, 6, 7})
    opening = Plane.new(normal: {0, 0, -1})

    stock
    |> Smith.pocket(tool, opening: opening, minimum_floor: 3)
    |> volume(18 * 16 * 12 - 4 * 4 * 9)

    stock
    |> Smith.pocket(tool, opening: opening, minimum_floor: 3.01)
    |> fails(:insufficient_floor)
  end

  test "an open mouth on one path cannot excuse a different path exiting a side" do
    stock = Smith.box(20, 16, 12)
    pair = %{ok: Smith.box(2, 2, 2, at: {1, 2, 6}), side: Smith.box(2, 2, 2, at: {17, 10, 4})}
    stock |> Smith.pocket(pair, direction: {1, 0, 1}) |> fails(:invalid_opening)
  end

  test "a previous pocket limits the remaining web even far from the outside walls" do
    stock = Smith.box(24, 16, 12) |> Smith.pocket(Smith.box(4, 4, 2, at: {4, 6, 3}), [])
    next = Smith.box(4, 4, 2, at: {9, 6, 3})
    stock |> Smith.pocket(next, minimum_wall: 1) |> volume(24 * 16 * 12 - 2 * 4 * 4 * 9)
    stock |> Smith.pocket(next, minimum_wall: 1.01) |> fails(:insufficient_wall, 3)
  end

  test "breakthrough leaves zero stock on the pierced face" do
    stock = Smith.box(20, 16, 12)
    bottom = Smith.box(4, 4, 2, at: {8, 6, -1})
    side = Smith.box(4, 4, 2, at: {-1, 6, 3})
    stock |> Smith.pocket(bottom, minimum_floor: 0.1) |> fails(:insufficient_floor)
    stock |> Smith.pocket(side, minimum_wall: 0.1) |> fails(:insufficient_wall)
  end

  test "a protected rib clear of the seat can be clipped by the allowance during removal" do
    stock = Smith.box(20, 16, 12)
    tool = Smith.box(4, 4, 2, at: {8, 6, 3})
    keep = %{rib: Smith.box(1, 2, 2, at: {12, 7, 8})}
    stock |> Smith.pocket(tool, protected: keep) |> volume(20 * 16 * 12 - 4 * 4 * 9)

    stock
    |> Smith.pocket(tool, protected: keep, clearance: 0.25)
    |> fails(:protected_interference)
  end

  test "a small but entirely removed protected solid is not a contact" do
    rib = Smith.box(0.0005, 0.0005, 0.0005, at: {8, 8, 7})
    stock = Smith.box(18, 18, 12)
    tool = Smith.box(4, 4, 2, at: {7, 7, 4})
    stock |> Smith.pocket(tool, protected: %{rib: rib}) |> fails(:protected_interference)
  end

  test "the opening normal's scale does not change the cut" do
    stock = Smith.box(18, 18, 12)
    tool = Smith.box(4, 4, 2, at: {7, 7, 4})
    plane = Plane.new(origin: {0, 0, 12}, normal: {0, 0, 1.0e200})
    stock |> Smith.pocket(tool, opening: plane) |> volume(18 * 18 * 12 - 4 * 4 * 8)
    bad = Plane.new(origin: {0, 0, Integer.pow(10, 350)})
    stock |> Smith.pocket(tool, opening: bad) |> fails(:invalid_plane)
  end

  test "a shallow but outward pull can still clear the support plane" do
    stock = Smith.box(100, 10, 10)
    tool = Smith.box(2, 2, 1, at: {2, 2, 9.999995})

    pull = [direction: {1, 0, 8.0e-8}]
    # At this width the faces of the upper prism are only 1.6e-7 mm apart.
    case Smith.evaluate(Smith.pocket(stock, tool, pull)) do
      {:ok, body} ->
        assert {:ok, v} = OCEx.volume(body.shape)
        assert_in_delta v, 10000 - 2 * 0.000005 * (2 + 62.5 / 2), 1.0e-6

      {:error, %Smith.Error{operation: :pocket, reason: reason}} ->
        assert reason in [:invalid_shape, :sweep_failed]
    end

    large = Smith.box(1000, 100, 100)
    part = Smith.box(20, 20, 10, at: {20, 20, 99.99995})
    cut = large |> Smith.pocket(part, pull) |> result()
    section_area(cut, Plane.xz(y: 30), 100_000 - 0.00005 * (20 + 625 / 2))
  end

  test "a pocket must remove stock, leave stock and exit through the chosen face" do
    stock = Smith.box(20, 16, 12)
    outside = Smith.box(2, 2, 2, at: {21, 6, 3})
    all = Smith.box(22, 18, 4, at: {-1, -1, -1})
    near_side = Smith.box(2, 2, 2, at: {16, 6, 3})
    stock |> Smith.pocket(outside, []) |> fails(:pocket_misses_body)
    stock |> Smith.pocket(all, []) |> fails(:empty_pocket_stock)
    stock |> Smith.pocket(near_side, direction: {2, 0, 1}) |> fails(:invalid_opening)
  end

  test "unsupported planes, non-outward pulls and ambiguous options fail at the pocket step" do
    stock = Smith.box(20, 16, 12)
    tool = Smith.box(4, 4, 2, at: {8, 6, 3})

    for {opts, reason} <- [
          {[opening: Plane.xy(z: 11)], :invalid_opening},
          {[opening: Plane.xy(z: 13)], :invalid_opening},
          {[direction: {0, 0, 0}], :invalid_direction},
          {[direction: {1, 0, 0}], :invalid_direction},
          {[direction: {0, 0, -1}], :invalid_direction},
          {[direction: {0, 0, 1}, removal_direction: {0, 0, 1}], :invalid_options},
          {[minimum_floor: -1], :invalid_options},
          {[minimum_wall: -1], :invalid_options},
          {[minimum_wall: 1, minimum_wall: 2], :invalid_options},
          {[depth: 3], :invalid_options}
        ] do
      stock |> Smith.pocket(tool, opts) |> fails(reason)
    end
  end
end
