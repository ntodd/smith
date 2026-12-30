# Run from the Smith checkout with `mix run examples/motion.exs`.
Code.require_file("sliding_box.exs", __DIR__)
alias Smith.{Inspection, Motion, Review}

File.mkdir_p!("output")
{:ok, box} = Smith.evaluate(SlidingBox.assembly())
question = [minimum: 0.2, resolution: 0.1]

show = fn report ->
  for phase <- report.phases do
    IO.puts("  #{phase.index}. #{phase.name}: #{phase.status}, #{phase.coverage}")
  end

  if event = report.first_violation do
    [a, b] = event.models
    pose = Enum.map_join(event.pose, ", ", fn {id, n} -> "#{id} #{Float.round(n / 1, 3)}" end)
    IO.puts("  #{a} and #{b} come within #{Float.round(event.measured, 3)} mm at #{pose}")
  end
end

# Every part is checked against every other part it moves past.
{:ok, opening} = Inspection.sequence(box, SlidingBox.opening(), question)
IO.puts("Press, slide, lift: #{opening.status}")
show.(opening)
[a, b] = opening.minimum_clearance.models
IO.puts("  Closest: #{a} and #{b}, #{Float.round(opening.minimum_clearance.measured, 3)} mm")

# The same three movements at once, to the same end position.
together =
  Motion.move(Motion.new(), [catch_travel: -2, lid_travel: 74, tray_lift: 30],
    name: "Press, slide and lift"
  )
{:ok, hasty} = Inspection.sequence(box, together, question)
IO.puts("All at once: #{hasty.status}")
show.(hasty)

for {name, report} <- [opening: opening, hasty: hasty] do
  {:ok, json} = Inspection.json(report)
  File.write!("output/Motion-#{name}.json", json)
end

{:ok, review} =
  Review.export(box,
    path: "output/Motion.html",
    title: "Opening the sliding box",
    sequence: opening,
    variants: [{"All at once", {box, sequence: hasty}}]
  )

IO.puts("Reports: output/Motion-opening.json, output/Motion-hasty.json")
IO.puts("Play it: #{review.path}")
