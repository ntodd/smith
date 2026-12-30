defmodule Smith.TravelPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Smith.Inspection

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  if @runs < 1, do: raise("SMITH_PROPERTY_RUNS must be positive")

  defp assert_crossing(event, crossing, resolution) do
    assert {lo, hi} = event.bracket
    assert lo <= crossing and crossing <= hi
    assert hi - lo <= resolution
    assert event.at == hi
  end

  property "an oblique approach crosses clearance, contact and volume limits in path units" do
    check all(
            {dx, dy, dz} <- member_of([{-3, 4, 0}, {-4, 0, -3}, {-6, -6, 3}]),
            gap <- member_of([1.32, 1.42, 1.52, 1.62, 1.72]),
            tenths <- integer(5..10),
            allowance <- member_of([0, 0.025, 0.05]),
            width <- integer(1..4),
            height <- integer(1..4),
            max_runs: @runs
          ) do
      # The slab spans the entire transverse motion, so penetration has constant cross section.
      speed = -dx / :math.sqrt(dx * dx + dy * dy + dz * dz)
      area = width * height
      minimum = tenths / 10
      resolution = 0.5
      body = Smith.box(2, width, height, at: {gap, 0, 0})
      slab = Smith.box(2, 16, 16, at: {-2, -8, -8})

      assert {:ok, travel} =
               Inspection.travel(body,
                 against: %{slab: slab},
                 direction: {dx, dy, dz},
                 distance: 4,
                 minimum: minimum,
                 tolerance: allowance,
                 volume_tolerance: area * 0.5,
                 resolution: resolution
               )

      assert travel.status == :failed
      crossing = (gap - minimum + allowance) / speed
      assert_crossing(travel.first_violation, crossing, resolution)
      assert_crossing(travel.first_contact, gap / speed, resolution)
      assert_crossing(travel.first_interference, (gap + 0.5) / speed, resolution)
      assert travel.compliant_travel <= crossing
      assert travel.unobstructed_travel <= (gap + 0.5) / speed

      assert_in_delta travel.first_violation.measured,
                      gap - speed * travel.first_violation.at,
                      1.0e-6

      interference = travel.first_interference

      assert_in_delta interference.interference_mm3,
                      area * (speed * interference.at - gap),
                      1.0e-6

      assert [interval] = travel.interference_intervals
      assert interval.maximum_at == 4
      assert_in_delta interval.maximum_interference_mm3, area * (speed * 4 - gap), 1.0e-6
    end
  end

  property "clockwise travel about a displaced hinge has a sinusoidal gap to a wall" do
    check all(
            x <- integer(-20..-1),
            y <- integer(1..20),
            radius <- integer(5..9),
            sweep <- integer(32..68),
            gap <- integer(2..5),
            margin <- member_of([-1, 1]),
            max_runs: @runs
          ) do
      # Below 90 degrees the same corner leads, moving south by radius * sin(angle).
      radians = :math.pi() / 180
      offset = radius * :math.sin(sweep * radians) + gap
      body = Smith.box(1, 1, 1, at: {x + radius - 1, y, 0})
      wall = Smith.box(radius + 2, 1, 3, at: {x, y - offset - 1, -1})
      minimum = gap + margin

      assert {:ok, travel} =
               Inspection.travel(body,
                 against: %{wall: wall},
                 origin: {x, y, 0},
                 axis: {0, 0, 3},
                 angle: -sweep,
                 minimum: minimum,
                 tolerance: 0,
                 resolution: 0.5
               )

      assert travel.requested_travel == sweep
      assert travel.unobstructed_travel == sweep
      assert travel.first_contact == nil
      assert travel.minimum_clearance.at == sweep
      assert_in_delta travel.minimum_clearance.measured, gap, 1.0e-6
      assert travel.analysis.clearance_lower_bound <= gap + 1.0e-7

      if minimum > gap do
        assert travel.status == :failed
        crossing = :math.asin((offset - minimum) / radius) / radians
        assert_crossing(travel.first_violation, crossing, 0.5 / travel.motion.speed)
        observed = offset - radius * :math.sin(travel.first_violation.at * radians)
        assert_in_delta travel.first_violation.measured, observed, 1.0e-6
      else
        assert travel.status == :passed
        assert travel.analysis.coverage == :continuous
        assert travel.first_violation == nil
        assert travel.compliant_travel == sweep
      end
    end
  end

  property "a narrow clearance deficit between coarse observations cannot pass as clear" do
    check all(
            station <- integer(0..3),
            width <- member_of([0.04, 0.06, 0.08]),
            gap <- member_of([0.1, 0.2, 0.3, 0.4, 0.5]),
            reach <- member_of([0.05, 0.075, 0.1]),
            max_runs: @runs
          ) do
      center = station + 0.25
      # At the limit the Y separation is `reach`, so the failing window misses every half-mm mark.
      minimum = :math.sqrt(gap * gap + reach * reach)
      body = Smith.box(1, width, 1)
      guide = Smith.box(1, width, 3, at: {1 + gap, -center, -1})

      assert {:ok, travel} =
               Inspection.travel(body,
                 against: %{guide: guide},
                 direction: {0, -2, 0},
                 distance: 4,
                 minimum: minimum,
                 tolerance: 0,
                 resolution: 1
               )

      assert travel.first_contact == nil

      case travel.status do
        :error ->
          assert travel.analysis.coverage == :inconclusive
          refute travel.analysis.unresolved_intervals == []
          assert travel.first_violation == nil
          assert travel.minimum_clearance.measured >= minimum

        :failed ->
          assert abs(travel.first_violation.at - center) < width + reach
          assert travel.first_violation.measured < minimum
      end

      closest = travel.minimum_clearance
      y_gap = max(abs(closest.at - center) - width, 0)
      assert_in_delta closest.measured, :math.sqrt(gap * gap + y_gap * y_gap), 1.0e-6
    end
  end
end
