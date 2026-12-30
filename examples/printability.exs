alias Smith.{Inspection, Measure, Print, PrintProfile, Review, Support}

profile = PrintProfile.new("Bench PLA", maximum_bridge: 16, contact_gap: 0.2)

foot = fn x ->
  Smith.box(10, 20, 12, at: {x, 0, 0})
end

base =
  Smith.box(48, 20, 3, at: {0, 0, 12})
  |> Smith.fuse(foot.(0))
  |> Smith.fuse(foot.(38))
  |> Smith.clean()
  |> Smith.cut(for x <- [5, 43], do: Smith.cylinder(2.25, 17, at: {x, 10, -1}))

legend =
  Smith.box(0.6, 8, 0.4, at: {21, 6, 15})
  |> Smith.fuse(Smith.box(0.6, 8, 0.4, at: {26.4, 6, 15}))
  |> Smith.fuse(Smith.box(4.8, 0.6, 0.4, at: {21.6, 9.7, 15}))
  |> Smith.clean()

{:ok, part} = Smith.fuse(base, legend) |> Smith.evaluate()
{:ok, roof} = Measure.thickness_at(part, point: {16, 8, 12}, direction: {0, 0, 1})

{:ok, report} =
  Inspection.printability(part,
    profile: profile,
    features: %{legend: {:added, base, part.revision}},
    checks: [
      :bridges,
      {:wall_thickness, except: [:legend]},
      {:feature_width, only: [:legend]},
      {:thickness, minimum: 3.2, within: {{12, 2, 12}, {18, 18, 15}}, direction: {0, 0, 1}},
      :unsupported_islands,
      :overhangs
    ]
  )

{:ok, ribs} = Support.generate(part, from: report, removal_direction: {0, 1, 0})
print = Print.new(part, profile: profile) |> Print.support(ribs)
{:ok, prepared} = Print.prepare(print)

{:ok, alternatives} =
  Inspection.orientations(part,
    profile: profile,
    candidates: [:top, :front],
    checks: [:bridges, :overhangs, :unsupported_islands]
  )

for candidate <- alternatives.candidates do
  IO.puts(
    "#{candidate.orientation}: #{candidate.status}, #{candidate.support_area_mm2} mm² requiring support"
  )
end

File.mkdir_p!("output")

{:ok, _} =
  Review.export(part,
    path: "output/Printability.html",
    title: "Bridge bracket",
    views: [:isometric, :front, :bottom, :top],
    inspections: %{"Build checks" => report},
    variants: [{"Breakaway rib", prepared.result}]
  )

IO.puts(
  "Roof: #{roof.value} mm. Open output/Printability.html to inspect the span and proposed rib."
)
