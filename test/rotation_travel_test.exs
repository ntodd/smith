defmodule Smith.RotationTravelTest do
  use ExUnit.Case, async: true
  alias Smith.{Geometry, Inspection}

  test "signed quarter turns use positive progress in degrees and world-space witnesses" do
    moving = Smith.sphere(1, at: {20, 20, 30})

    for sign <- [-1, 1] do
      # The tilted axis turns +X toward {0, 0.8, -0.6} about the translated pivot.
      radial_point = fn r -> {10, 20 + sign * 0.8 * r, 30 - sign * 0.6 * r} end
      stop = Smith.sphere(1, at: radial_point.(13))

      assert {:ok, travel} =
               Inspection.travel(moving,
                 against: %{stop: stop},
                 axis: {0, 3, 4},
                 origin: {10, 20, 30},
                 angle: sign * 90,
                 minimum: 0.5,
                 tolerance: 1.0e-6,
                 method: :sampled,
                 resolution: 10
               )

      assert travel.status == :passed
      assert travel.unit == :degrees
      assert travel.requested_travel == 90
      assert travel.unobstructed_travel == 90
      assert travel.compliant_travel == 90
      assert travel.motion.angle == sign * 90
      assert travel.motion.origin == {10, 20, 30}
      assert {x, y, z} = travel.motion.axis
      assert_in_delta x, 0, 1.0e-12
      assert_in_delta y, 0.6, 1.0e-12
      assert_in_delta z, 0.8, 1.0e-12

      closest = travel.minimum_clearance
      assert closest.at == 90
      assert_in_delta closest.measured, 1, 1.0e-6
      assert Geometry.norm(Geometry.vector(closest.point_a, radial_point.(11))) < 1.0e-6
      assert Geometry.norm(Geometry.vector(closest.point_b, radial_point.(12))) < 1.0e-6
    end
  end

  test "a full clockwise turn catches an obstacle between identical endpoint poses" do
    moving = Smith.box(1, 1, 1, at: {15.5, 19.5, 30})
    stop = Smith.box(1, 1, 1, at: {9.5, 25.5, 30})

    assert {:ok, travel} =
             Inspection.travel(moving,
               against: %{stop: stop},
               axis: {0, 0, 2},
               origin: {10, 20, 0},
               angle: -360,
               minimum: 0,
               tolerance: 1.0e-6,
               resolution: 0.05
             )

    assert travel.status == :failed
    assert travel.requested_travel == 360
    # The farthest corner's speed depends on distance to the axis, not the pivot.
    speed = :math.sqrt(6.5 ** 2 + 0.5 ** 2) * :math.pi() / 180
    assert travel.motion.speed >= speed
    assert_in_delta travel.motion.speed, speed, 1.0e-6

    # At first contact the two inner corners coincide, before alignment at 270°.
    contact = 270 - 2 * :math.atan(0.5 / 5.5) * 180 / :math.pi()
    assert_in_delta travel.first_contact.at, contact, 0.5
    assert_in_delta travel.unobstructed_travel, contact, 0.5
    assert travel.first_interference.against == "stop"
    assert {:ok, common} = Inspection.interference(travel, at: 270, against: :stop)
    assert {:ok, volume} = OCEx.volume(common.shape)
    assert_in_delta volume, 1, 1.0e-6
  end

  test "rotation requires exactly one complete motion and a nonzero numeric axis and angle" do
    body = Smith.box(1, 1, 1)

    opts = [
      against: %{stop: Smith.box(1, 1, 1, at: {4, 0, 0})},
      minimum: 0,
      tolerance: 1.0e-6,
      resolution: 1
    ]

    rotation = [axis: {0, 0, 1}, origin: {0, 0, 0}, angle: 90]

    for invalid <- [
          Keyword.delete(rotation, :axis),
          Keyword.delete(rotation, :origin),
          Keyword.delete(rotation, :angle),
          Keyword.put(rotation, :axis, {0, 0, 0}),
          Keyword.put(rotation, :axis, {0, 1}),
          Keyword.put(rotation, :axis, {0, :y, 1}),
          Keyword.put(rotation, :origin, {0, 0, nil}),
          Keyword.put(rotation, :angle, 0.0),
          Keyword.put(rotation, :angle, "90"),
          rotation ++ [axis: {1, 0, 0}],
          rotation ++ [direction: {1, 0, 0}],
          rotation ++ [distance: 2],
          rotation ++ [direction: {1, 0, 0}, distance: 2]
        ] do
      assert {:error, %Smith.Error{reason: :invalid_options}} =
               Inspection.travel(body, opts ++ invalid)
    end
  end
end
