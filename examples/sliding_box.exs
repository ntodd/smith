defmodule SlidingBox do
  @moduledoc """
  A printable box with a sliding lid, a push-down catch and a lift-out tray.

  Every dimension that matters to a fit is a parameter, so the requirements in
  `sliding_box_test.exs` can check the design at its nominal size and elsewhere.
  Gaps are per side, in millimeters. The box is 74 × 44 × 24 mm.

  The catch needs something to hold it up. Glue a soft foam strip into the 2.5 mm
  space below it: the foam returns the catch and keeps it from falling out. The
  model leaves the foam out, so the tests take the raised position as given.
  """
  alias Smith.{Assembly, Motion, Plane}

  @defaults %{
    lid_thickness: 2.0,
    groove_height: 2.5,
    lid_width: 40.4,
    groove_width: 41.0,
    catch_height: 13.2,
    catch_gap: 0.3
  }

  @length 74
  @width 44
  # The shell's grooves and the lid are both drawn around this height.
  @lid_center 20

  def defaults, do: @defaults

  @doc "Merges changes into the default dimensions, rejecting misspelled names."
  def params(changes \\ []) do
    changes |> Enum.to_list() |> Keyword.validate!(Enum.to_list(@defaults)) |> Map.new()
  end

  @doc "Catch height left in front of a lid that is lifted to the top of its grooves."
  def engagement(p \\ @defaults),
    do: 7 + p.catch_height - (@lid_center + p.groove_height / 2 - p.lid_thickness)

  def shell(p \\ @defaults) do
    groove_z = @lid_center - p.groove_height / 2

    Smith.box(@length, @width, 24)
    |> Smith.cut([
      # Cavity, then the opening above the front wall that lets the lid leave.
      Smith.box(61, 38, 24, at: {3, 3, 3}),
      Smith.box(11, 38, 24, at: {64, 3, groove_z}),
      Smith.box(@length, p.groove_width, p.groove_height,
        at: {3, (@width - p.groove_width) / 2, groove_z}
      ),
      # Well for the catch in the thick front wall, 2.5 mm deeper than the catch.
      Smith.box(3 + 2 * p.catch_gap, 8 + 2 * p.catch_gap, 24,
        at: {67.5 - p.catch_gap, 18 - p.catch_gap, 4.5}
      )
    ])
  end

  def lid(p \\ @defaults) do
    z = @lid_center - p.lid_thickness / 2

    Smith.box(70.7, p.lid_width, p.lid_thickness, at: {3.3, (@width - p.lid_width) / 2, z})
    |> Smith.cut(
      Smith.box(3 + 2 * p.catch_gap, 8 + 2 * p.catch_gap, 9,
        at: {67.5 - p.catch_gap, 18 - p.catch_gap, z - 1}
      )
    )
  end

  def catch_block(p \\ @defaults), do: Smith.box(3, 8, p.catch_height, at: {67.5, 18, 7})

  def tray do
    Smith.box(60, 37, 14, at: {3.5, 3.5, 3.2})
    |> Smith.cut(for x <- [5, 34.25], do: Smith.box(27.75, 34, 14, at: {x, 5, 4.7}))
  end

  @doc "A 12 mm slice of the shell and lid, enough to measure the fit before printing the box."
  def fit_coupon(p \\ @defaults) do
    slice = Smith.box(12, @width, 24, at: {40, 0, 0})
    %{shell: Smith.common(shell(p), slice), lid: Smith.common(lid(p), slice)}
  end

  @doc """
  The installed box. Three joints describe how it works: `lid_travel` slides the
  lid out along X, `catch_travel` presses the catch down and `tray_lift` raises
  the tray. All start at zero, with the lid closed and the catch up.
  """
  def assembly(p \\ @defaults, pose \\ []) do
    pose = Keyword.validate!(pose, lid_travel: 0, catch_travel: 0, tray_lift: 0)

    Assembly.new(:sliding_box)
    |> Assembly.part(:shell, shell(p))
    |> Assembly.part(:lid, lid(p), exploded_offset: {0, 0, 40})
    |> Assembly.part(:catch, catch_block(p), exploded_offset: {0, 0, 24})
    |> Assembly.part(:tray, tray(), exploded_offset: {0, 0, 20})
    |> Assembly.joint(:rail, on: :shell, at: Plane.yz())
    |> Assembly.joint(:floor, on: :shell)
    |> Assembly.joint(:lid_travel, on: :lid, at: Plane.yz())
    |> Assembly.joint(:catch_travel, on: :catch)
    |> Assembly.joint(:tray_lift, on: :tray)
    |> Assembly.connect(:lid_travel,
      to: :rail,
      kind: :linear,
      offset: pose[:lid_travel],
      limits: [offset: {-1, 80}]
    )
    |> Assembly.connect(:catch_travel,
      to: :floor,
      kind: :linear,
      offset: pose[:catch_travel],
      limits: [offset: {-2.5, 0}]
    )
    |> Assembly.connect(:tray_lift,
      to: :floor,
      kind: :linear,
      offset: pose[:tray_lift],
      limits: [offset: {0, 40}]
    )
  end

  @doc "How to open the box: catch down, lid out, tray up."
  def opening do
    Motion.new()
    |> Motion.move([catch_travel: -2], name: "Press the catch")
    |> Motion.move([lid_travel: 74], name: "Slide the lid out")
    |> Motion.move([tray_lift: 30], name: "Lift out the tray")
  end
end
