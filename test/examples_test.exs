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

  test "the printable fit coupon keeps the full design gap" do
    coupon = SlidingBox.fit_coupon()
    assert_clearance(coupon, :lid, :shell, minimum: 0.25)
    for {_, part} <- coupon, do: assert({:ok, [_]} = OCEx.solids(evaluate!(part).shape))
  end
end
