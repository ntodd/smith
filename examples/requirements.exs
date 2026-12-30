# Run from the Smith checkout with `mix run examples/requirements.exs`.
Code.require_file("sliding_box.exs", __DIR__)
alias Smith.{Inspection, PrintProfile, Review}

p = SlidingBox.defaults()
File.mkdir_p!("output")

export = fn model, name ->
  {:ok, result} = Smith.evaluate(model)
  {:ok, files} = Smith.export(result, "output", name: name, on_bed: true)
  IO.puts("#{name}: #{files.three_mf}")
end

# Print the coupon first. It is the same fit as the box in a fraction of the time.
coupon = SlidingBox.fit_coupon(p)
export.(coupon.shell, "fit-coupon-shell")
export.(coupon.lid, "fit-coupon-lid")

export.(SlidingBox.shell(p), "sliding-box-shell")
export.(SlidingBox.lid(p), "sliding-box-lid")
export.(SlidingBox.catch_block(p), "sliding-box-catch")
export.(SlidingBox.tray(), "sliding-box-tray")

{:ok, closed} = SlidingBox.assembly(p) |> Smith.evaluate()

{:ok, held} =
  Inspection.run(%{box: closed},
    checks: [
      {:first_contact, :box, :catch,
       joint: :lid_travel, offset: {0, 2}, expected: 0.3, tolerance: 0.02, resolution: 0.01}
    ]
  )

{:ok, walls} =
  Inspection.printability(closed, profile: PrintProfile.preset(:pla), checks: [:wall_thickness])

{:ok, review} =
  Review.export(closed,
    path: "output/Requirements.html",
    title: "Sliding box",
    views: [:installed, :exploded, :top, :front],
    controls: [
      catch_travel: [label: "Press catch", step: 0.5],
      lid_travel: [label: "Slide lid", step: 1],
      tray_lift: [label: "Lift tray", step: 1]
    ],
    scenes: [
      [name: "Closed", view: :isometric],
      [name: "Lid stopped by the catch", pose: [lid_travel: 0.3], highlight: [:catch]],
      [name: "Lid open", pose: [catch_travel: -2, lid_travel: 74]],
      [name: "Tray out", pose: [catch_travel: -2, lid_travel: 74, tray_lift: 30]]
    ],
    inspections: %{"Lid meets the catch" => held, "Walls" => walls}
  )

IO.puts("Open #{review.path}")
