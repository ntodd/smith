# Run from the Smith checkout with `mix run examples/tolerances.exs`.
Code.require_file("sliding_box.exs", __DIR__)
alias Smith.{Calibration, Inspection, Review, Tolerance}

File.mkdir_p!("output")

export = fn model, name ->
  {:ok, result} = Smith.evaluate(model)
  {:ok, files} = Smith.export(result, "output", name: name, on_bed: true)
  IO.puts("#{name}: #{files.three_mf}")
end

# 1. Print these three parts at least five times, as separate jobs, with the process
#    you will use for the box. A short slice has the same fit sizes as the full lid.
coupon = SlidingBox.fit_coupon()
export.(coupon.shell, "fit-shell")
export.(coupon.lid, "fit-lid")
export.(SlidingBox.catch_block(), "fit-catch")

# 2. Replace these made-up readings with yours, in mm. Measure the same feature, along
#    the same axis, that the design depends on: a pin says nothing about a lid's height.
readings = [
  groove_width: [40.93, 40.96, 40.91, 40.95, 40.94],
  lid_width: [40.46, 40.49, 40.44, 40.47, 40.45],
  groove_height: [2.44, 2.46, 2.43, 2.45, 2.44],
  lid_thickness: [2.03, 2.02, 2.04, 2.03, 2.01],
  catch_height: [13.18, 13.21, 13.17, 13.2, 13.19]
]

# Center each size on what was printed. The variation is per side, so a whole
# width or height varies by twice as much.
sizes =
  for {name, values} <- readings do
    drawn = Map.fetch!(SlidingBox.defaults(), name)
    {:ok, spread} = Calibration.spread(values, modeled: drawn)
    {name, {spread.mean, 2 * spread.variation}}
  end

# 3. Does every lid slide in every shell, and does every catch still hold it?
{:ok, report} =
  Tolerance.analyze(
    sizes,
    fn sizes ->
      p = SlidingBox.params(sizes)

      %{
        gap: Inspection.clearance(SlidingBox.lid(p), against: SlidingBox.shell(p)),
        engagement: SlidingBox.engagement(p)
      }
    end,
    assume: :worst_at_limits,
    requirements: [gap: [minimum: 0.1], engagement: [minimum: 0.6]]
  )

{:ok, json} = Inspection.json(report)
File.write!("output/Tolerances.json", json)

show = fn
  nil -> "none"
  n -> "#{:erlang.float_to_binary(n / 1, decimals: 3)} mm"
end

for r <- report.responses do
  worst = r.worst && r.worst.value
  IO.puts("#{r.name}: #{r.status}, worst #{show.(worst)}, margin #{show.(r.margin)}")
end

if report.status != :passed, do: IO.puts("#{report.status}: see output/Tolerances.json")

# 4. Draw the tightest pair, and export it to feel how that fit slides. The printer adds
#    its own error again, so measure this pair too. A 12 mm slice cannot show how the full
#    lid slides or latches.
[gap, _] = report.responses

if gap.worst do
  tight = SlidingBox.params(gap.worst.inputs)

  # Parts that overlap could not be assembled, so there is no fit to feel.
  if gap.limit != :overlap do
    coupon = SlidingBox.fit_coupon(tight)
    export.(coupon.shell, "tightest-shell")
    export.(coupon.lid, "tightest-lid")
  end

  # Look along the lid at a section through its rails, where the two fits differ.
  rails = [
    name: "Rails",
    view: :right,
    clip: {Smith.Plane.yz(x: 40), :negative},
    highlight: [:lid]
  ]

  {:ok, review} =
    Review.export(SlidingBox.assembly(),
      path: "output/Tolerances.html",
      title: "Lid fit across print variation",
      scenes: [rails],
      variants: [{"Tightest", {SlidingBox.assembly(tight), scenes: [rails]}}]
    )

  IO.puts("Open #{review.path}")
end
