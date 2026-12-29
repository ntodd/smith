# Run from the Smith checkout with `mix run examples/review.exs`.
alias Smith.{Assembly, Inspection, Plane, Review}

round_box = fn size, at, radius ->
  {x, y, z} = size
  Smith.box(x, y, z, at: at) |> Smith.fillet(edges: {:parallel, :z}, radius: radius)
end

shell =
  round_box.({114, 76, 22}, {0, 0, 0}, 6)
  |> Smith.cut(round_box.({108, 70, 20}, {3, 3, 4}, 3))

insert =
  round_box.({107, 69, 16}, {3.5, 3.5, 4}, 3)
  |> Smith.cut(for x <- [9, 60], do: round_box.({45, 58, 14}, {x, 9, 8}, 6))

lid =
  round_box.({114, 76, 3}, {0, 0, 22.6}, 6)
  |> Smith.cut(Smith.cylinder(7, 5, at: {98, 38, 22}))

{:ok, assembly} =
  Assembly.new(:organizer)
  |> Assembly.part(:shell, shell)
  |> Assembly.part(:insert, insert, exploded_offset: {0, 0, 31})
  |> Assembly.part(:lid, lid, exploded_offset: {0, 0, 62})
  |> Assembly.joint(:guide, on: :shell, at: Plane.yz())
  |> Assembly.joint(:lid_travel, on: :lid, at: Plane.yz())
  |> Assembly.connect(:lid_travel,
    to: :guide,
    kind: :linear,
    offset: 54,
    limits: [offset: {0, 114}]
  )
  |> Assembly.joint(:seat, on: :shell)
  |> Assembly.joint(:insert_height, on: :insert)
  |> Assembly.connect(:insert_height, to: :seat, kind: :linear, limits: [offset: {0, 35}])
  |> Smith.evaluate()

{:ok, travel} =
  Inspection.travel(assembly,
    joint: :lid_travel,
    offset: {0, 114},
    against: [:shell, :insert],
    minimum: 0.25,
    tolerance: 1.0e-6,
    resolution: 0.25
  )

:passed = travel.status
:continuous = travel.analysis.coverage
File.mkdir_p!("output")

{:ok, review} =
  Review.export(assembly,
    path: "output/Review.html",
    title: "Two-compartment organizer",
    views: [:installed, :exploded, :isometric, :top, :front, :right],
    controls: [
      lid_travel: [label: "Lid travel", step: 1],
      insert_height: [label: "Insert lift", step: 0.5]
    ],
    scenes: [
      [name: "Closed", view: :isometric, pose: [lid_travel: 0]],
      [name: "Lift out", pose: [lid_travel: 114, insert_height: 30], highlight: [:insert]],
      [name: "Section", view: :front, clip: {Plane.xz(y: 38), :negative}]
    ],
    annotations: [[on: :lid, at: {98, 38, 25.6}, text: "14 mm finger pull"]],
    inspections: %{"Lid clearance" => travel},
    studio: [views: [:installed, :exploded, :top], quality: :final, width: 960, height: 640]
  )

IO.puts("#{review.path} · #{review.bytes} bytes · #{review.export_id}")
