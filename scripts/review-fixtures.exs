[dir] = System.argv()
File.mkdir_p!(dir)

{:ok, _} =
  Smith.Review.export(Smith.box(32, 16, 4) |> Smith.hole(on: :top, diameter: 6, through: :all),
    path: Path.join(dir, "Plate.html"),
    title: "Plate </script><script>window.injected = true</script> · Ω",
    views: [:isometric, :top, :right]
  )

alias Smith.Assembly

base =
  Smith.box(86, 48, 5)
  |> Smith.fillet(edges: {:parallel, :z}, radius: 4)
  |> Smith.cut(for x <- [6, 80], y <- [6, 42], do: Smith.cylinder(2.4, 7, at: {x, y, -1}))

rail = Smith.box(72, 5, 6) |> Smith.fillet(edges: {:parallel, :x}, radius: 1.4)

rails =
  Assembly.new(:rails)
  |> Assembly.part(:left_rail, rail, position: {7, 11, 5}, exploded_offset: {0, -5, 0})
  |> Assembly.part(:right_rail, rail, position: {7, 32, 5}, exploded_offset: {0, 5, 0})

carriage =
  Smith.box(26, 36, 9, at: {30, 6, 11})
  |> Smith.fillet(edges: {:parallel, :z}, radius: 3)
  |> Smith.cut(for x <- [36, 50], y <- [13, 35], do: Smith.cylinder(2, 12, at: {x, y, 10}))

stage =
  Assembly.new(:stage)
  |> Assembly.part(:base, base)
  |> Assembly.subassembly(:rails, rails, exploded_offset: {0, 0, 11})
  |> Assembly.part(:carriage, carriage, exploded_offset: {0, 0, 26})

{:ok, _} =
  Smith.Review.export(stage,
    title: "Linear stage",
    views: [:installed, :exploded, :top, :front, :right],
    path: Path.join(dir, "Assembly.html")
  )

axis = Smith.Plane.yz()

slide =
  stage
  |> Assembly.joint(:fixed, on: :base, at: axis)
  |> Assembly.joint(:slide, on: :carriage, at: axis)
  |> Assembly.connect(:slide, to: :fixed, kind: :linear, limits: [offset: {-20, 21}])

{:ok, _} =
  Smith.Review.export(slide,
    title: "Linear stage",
    views: [:installed, :exploded, :top, :front, :right],
    controls: [slide: [label: "Travel", step: 2]],
    scenes: [
      [name: "Home", view: :isometric],
      [
        name: "Section",
        pose: [slide: 7.25],
        highlight: [:carriage],
        clip: {Smith.Plane.xz(y: 24), :positive}
      ]
    ],
    annotations: [[on: :carriage, at: {43, 24, 20}, text: "Mounting surface"]],
    variants: [Tall: Smith.box(10, 20, 50)],
    path: Path.join(dir, "Motion.html")
  )

pivot =
  stage
  |> Assembly.joint(:fixed, on: :base)
  |> Assembly.joint(:pivot, on: :carriage)
  |> Assembly.connect(:pivot,
    to: :fixed,
    kind: :cylindrical,
    offset: 4,
    limits: [offset: {4, 4}, angle: {0, 10.123456789123}]
  )

{:ok, _} =
  Smith.Review.export(pivot,
    controls: [pivot: [step: 3]],
    path: Path.join(dir, "Locked.html")
  )
