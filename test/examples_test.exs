# The shipped requirement suites define their own test modules and run with this suite.
Code.require_file("../examples/sliding_box_test.exs", __DIR__)

defmodule Smith.ExampleRequirementsTest do
  # OCEx serializes kernel calls, so running this beside other geometry tests
  # only spends its timeouts, and theirs, waiting for each other.
  use Smith.Case, async: false

  defp failure(fun), do: assert_raise(ExUnit.AssertionError, fun).message

  # A suite that cannot fail proves nothing about the design it accepts.
  test "the sliding box requirements reject designs that would not work" do
    fat = evaluate!(SlidingBox.assembly(SlidingBox.params(lid_thickness: 2.3)))

    assert failure(fn -> assert_clearance(fat, :lid, :shell, minimum: 0.25) end) =~
             "short by   0.15 mm"

    for change <- [[catch_height: 11.9], [catch_gap: 0.6]] do
      loose = evaluate!(SlidingBox.assembly(SlidingBox.params(change)))
      play = [joint: :lid_travel, offset: {0, 0.5}, against: :catch]
      assert failure(fn -> assert_blocked(loose, play) end) =~ "nothing obstructed"
    end

    assert_raise ArgumentError, fn -> SlidingBox.params(lid_thicknes: 2) end
  end

  test "the engagement formula agrees with the modeled catch and lid" do
    for change <- [[], [groove_height: 2.7, lid_thickness: 1.8, catch_height: 13.1]] do
      p = SlidingBox.params(change)
      play = (p.groove_height - p.lid_thickness) / 2
      # Lift the lid to the top of its grooves and push it into the raised catch.
      lid = Smith.translate(SlidingBox.lid(p), {p.catch_gap + 1, 0, play})
      {:ok, common} = Smith.common(lid, SlidingBox.catch_block(p)) |> Smith.evaluate()
      {:ok, {{_, _, low}, {_, _, high}}} = OCEx.bounds(common.shape)
      assert_in_delta high - low, SlidingBox.engagement(p), 1.0e-6
    end
  end

  # The parts are printed separately, so a thin lid cannot move the shell's grooves.
  test "changing the lid leaves the shell alone" do
    assert SlidingBox.shell(SlidingBox.params(lid_thickness: 1.8, lid_width: 40)) ==
             SlidingBox.shell()

    worst = SlidingBox.params(groove_height: 2.7, lid_thickness: 1.8, catch_height: 13.1)
    # Groove top 21.35, lid 1.8 thick, catch top 20.1.
    assert_in_delta SlidingBox.engagement(worst), 0.55, 1.0e-9
  end

  test "parts that vary more than the design allows are reported with the worst pair" do
    message =
      failure(fn ->
        assert_tolerance(
          [groove_width: {41, 0.25}, lid_width: {40.4, 0.25}],
          fn sizes ->
            p = SlidingBox.params(sizes)
            %{gap: Smith.Inspection.clearance(SlidingBox.lid(p), SlidingBox.shell(p))}
          end,
          assume: :worst_at_limits,
          requirements: [gap: [minimum: 0.1]],
          model: &SlidingBox.assembly(SlidingBox.params(&1))
        )
      end)

    assert message =~ "0.05 mm at groove_width 40.75, lid_width 40.65"
    assert message =~ "review.html"
  end

  test "the printable fit coupon keeps the full design gap" do
    coupon = SlidingBox.fit_coupon()
    assert_clearance(coupon, :lid, :shell, minimum: 0.25)
    for {_, part} <- coupon, do: assert({:ok, [_]} = OCEx.solids(evaluate!(part).shape))
  end
end
