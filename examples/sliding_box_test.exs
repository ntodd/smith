# Requirements for examples/sliding_box.exs. In a project, keep a file like this
# in test/ and run it with `mix test`. From a Smith checkout it runs with the suite.
Code.require_file("sliding_box.exs", __DIR__)

defmodule SlidingBoxTest do
  # Native calls run one at a time, so `async: true` would only add waiting.
  use Smith.Case

  # Checking real geometry takes seconds, and longer on a slow CI runner.
  @moduletag timeout: 300_000

  setup_all do
    p = SlidingBox.defaults()

    %{
      closed: evaluate!(SlidingBox.assembly(p)),
      released: evaluate!(SlidingBox.assembly(p, catch_travel: -2))
    }
  end

  test "parts keep their design gaps when closed", %{closed: box} do
    assert_clearance(box, :lid, :shell, minimum: 0.25)
    assert_clearance(box, :catch, :shell, minimum: 0.3)
    assert_clearance(box, :catch, :lid, minimum: 0.3)
    assert_clearance(box, :tray, :shell, minimum: 0.2)
    assert_clearance(box, :tray, :lid, minimum: 1)
  end

  test "press, slide, lift: every part stays clear of every other", %{closed: box} do
    report = assert_sequence(box, SlidingBox.opening(), minimum: 0.2, resolution: 0.1)
    assert report.analysis.coverage == :continuous
  end

  test "the lid slides out once the catch is down", %{released: box} do
    travel =
      assert_travel(box,
        joint: :lid_travel,
        offset: {0, 74},
        against: [:shell, :catch, :tray],
        minimum: 0.2,
        resolution: 0.1
      )

    assert travel.analysis.coverage == :continuous
  end

  test "a catch held up by its foam gives the lid at most 0.5 mm of play", %{closed: box} do
    assert_blocked(box, joint: :lid_travel, offset: {0, 0.5}, against: :catch)
    assert_blocked(box, joint: :lid_travel, offset: {0, -0.5}, against: [:shell, :catch])
  end

  test "the lid meets the catch 0.3 mm out", %{closed: box} do
    assert_first_contact(box,
      joint: :lid_travel,
      offset: {0, 2},
      against: :catch,
      expected: 0.3,
      tolerance: 0.02,
      resolution: 0.01
    )
  end

  test "the closed lid keeps the tray in the box", %{closed: box} do
    assert_blocked(box, joint: :tray_lift, offset: {0, 3}, against: :lid)
  end

  # These tolerances are examples. Replace them with sizes measured from your prints.
  test "the lid slides and stays latched when every part is slightly off" do
    p = SlidingBox.defaults()

    assert_tolerance(
      [
        groove_width: {p.groove_width, 0.15},
        lid_width: {p.lid_width, 0.15},
        groove_height: {p.groove_height, 0.1},
        lid_thickness: {p.lid_thickness, 0.1},
        catch_height: {p.catch_height, 0.1}
      ],
      fn sizes ->
        p = SlidingBox.params(sizes)

        %{
          gap: Smith.Inspection.clearance(SlidingBox.lid(p), against: SlidingBox.shell(p)),
          engagement: SlidingBox.engagement(p)
        }
      end,
      assume: :worst_at_limits,
      requirements: [gap: [minimum: 0.1], engagement: [minimum: 0.6]],
      model: &SlidingBox.assembly(SlidingBox.params(&1))
    )
  end

  test "walls and floors suit a 0.4 mm nozzle" do
    profile = Smith.PrintProfile.preset(:pla)
    p = SlidingBox.defaults()

    for part <- [
          SlidingBox.shell(p),
          SlidingBox.lid(p),
          SlidingBox.catch_block(p),
          SlidingBox.tray()
        ] do
      assert_printability(part, profile: profile, checks: [:wall_thickness, :floor_thickness])
    end
  end
end
