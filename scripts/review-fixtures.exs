[dir] = System.argv()
File.mkdir_p!(dir)

stock = Smith.box(18, 18, 10)
tool = Smith.box(4, 4, 3, at: {7, 7, 3})

{:ok, pocket} =
  Smith.Inspection.pocket(stock, tool,
    clearance: 0.5,
    minimum_floor: 3,
    method: :sampled,
    resolution: 2
  )

{:ok, diff} = Smith.Inspection.compare(stock, pocket.result)

{:ok, walls} =
  Smith.Inspection.run(%{insert: pocket.result},
    checks: [{:wall_thickness, :insert, minimum: 3, tolerance: 0}]
  )

{:ok, _} =
  Smith.Review.export(pocket.result,
    path: Path.join(dir, "Pocket.html"),
    title: "Pocket depth",
    inspections: %{depth: pocket, thickness: walls, change: diff}
  )

{:ok, _} =
  Smith.Review.export(Smith.box(32, 16, 4) |> Smith.hole(on: :top, diameter: 6, through: :all),
    path: Path.join(dir, "Plate.html"),
    title: "Plate </script><script>window.injected = true</script> · Ω",
    views: [:isometric, :top, :right]
  )

{:ok, _} =
  Smith.Review.export(Smith.box(400, 12, 32),
    path: Path.join(dir, "Bars.html"),
    title: "Bars",
    views: [:front, :isometric, :right, :top],
    variants: [Tall: Smith.box(32, 12, 400)]
  )

roof = Smith.box(30, 12, 1.5, at: {0, 0, 10})

arch =
  roof
  |> Smith.fuse(Smith.box(3, 12, 10))
  |> Smith.fuse(Smith.box(3, 12, 10, at: {27, 0, 0}))
  |> Smith.clean()

profile = Smith.PrintProfile.new(:bench, maximum_bridge: 16)
{:ok, build} = Smith.Inspection.printability(arch, profile: profile, checks: [:bridges])

{:ok, details} =
  Smith.Inspection.run(%{model: arch},
    profile: profile,
    features: %{model: %{"<rim>" => {:solid, roof}}},
    checks: [
      {:wall_thickness, :model, only: ["<rim>"], minimum: 2},
      {:overhang, :model,
       build_direction: {0, 0, 1}, reference_point: {0, 0, 0}, contact_tolerance: 1.0e-6}
    ]
  )

{:ok, _} =
  Smith.Review.export(arch,
    title: "Bridge inspection",
    path: Path.join(dir, "Printability.html"),
    views: [:isometric, :top],
    inspections: %{build: build, details: details},
    variants: [{"Blank", Smith.box(3, 3, 3)}]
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

latch =
  Assembly.new(:latch)
  |> Assembly.part(:base, Smith.box(1, 1, 1, at: {5, 0, 0}))
  |> Assembly.part(:rod, Smith.box(1, 1, 1), exploded_offset: {0, 2, 0})
  |> Assembly.part(:stop, Smith.box(1, 1, 1, at: {0, 0, 4}))
  |> Assembly.joint(:rail, on: :base)
  |> Assembly.joint(:pin, on: :rod)
  |> Assembly.connect(:pin,
    to: :rail,
    kind: :cylindrical,
    offset: 2,
    limits: [offset: {0, 8}, angle: {-90, 90}]
  )

{:ok, report} =
  Smith.Inspection.travel(latch,
    joint: :pin,
    offset: {7, 1},
    against: [:stop],
    resolution: 1,
    tolerance: 0,
    method: :sampled
  )

{:ok, _} =
  Smith.Review.export(latch,
    title: "Pin stop",
    controls: [pin: [step: 3]],
    views: [:installed, :exploded, :front],
    inspections: %{stroke: report},
    path: Path.join(dir, "Evidence.html")
  )

{:ok, outside} =
  Smith.Inspection.travel(latch,
    joint: :pin,
    offset: {7, 3},
    against: [:base],
    resolution: 1,
    tolerance: 0
  )

{:ok, between} =
  Smith.Inspection.travel(latch,
    joint: :pin,
    offset: {7, 1},
    against: [:base],
    resolution: 2,
    tolerance: 0,
    method: :sampled
  )

{:ok, _} =
  Smith.Review.export(latch,
    inspections: %{outside: outside, between: between},
    path: Path.join(dir, "FixedEvidence.html")
  )

held = Smith.Case.assert_blocked(latch, joint: :pin, offset: {2, 5}, against: :stop)

{:ok, _} =
  Smith.Review.export(latch,
    controls: [pin: [step: 1]],
    inspections: %{retention: held},
    path: Path.join(dir, "Retention.html")
  )

{:ok, _} =
  Smith.Review.export(slide,
    path: Path.join(dir, "Studio.html"),
    title: "Linear stage",
    controls: [slide: [label: "Travel", step: 1]],
    studio: [views: [:installed, :exploded], quality: :draft],
    annotations: [[on: :carriage, at: {43, 24, 20}, text: "Mounting surface"]]
  )

cover = Assembly.new(:cover) |> Assembly.part(:cover, Smith.box(40, 20, 5))

{:ok, _} =
  Smith.Review.export(Smith.box(5, 10, 1),
    path: Path.join(dir, "Variants.html"),
    variants: [
      {"Lid", {cover, scenes: [[name: "Identify", highlight: [:cover]]]}},
      {"Assembly", stage},
      {"Decimals", {slide, controls: [slide: [range: {-0.3, 0.3}, step: 0.1]]}}
    ]
  )

triangle =
  Smith.polygon([{2, 0, 0}, {4, 0, 0}, {3, :math.sqrt(3), 0}]) |> Smith.extrude({0, 0, 0.2})

stripe = Smith.box(0.2, 8, 0.2)
material = Smith.Material.new(:ink, color: "#336699")

badge =
  Smith.Part.new(:badge)
  |> Smith.Part.region(:line, stripe, material: material)
  |> Smith.Part.region(:triangle, triangle, material: material)

{:ok, checks} =
  Smith.Inspection.run(%{badge: badge},
    checks: [{:feature_width, :badge, normal: {0, 0, 1}, minimum: 0.6, tolerance: 1.0e-6}]
  )

{:ok, _} =
  Smith.Review.export(badge, path: Path.join(dir, "Samples.html"), inspections: %{width: checks})

# Lift the bar, then drive through. Doing both at once collides.
frame =
  Assembly.new(:gate)
  |> Assembly.part(:base, Smith.box(40, 10, 1))
  |> Assembly.part(:cart, Smith.box(6, 6, 4, at: {1, 2, 1.5}))
  |> Assembly.part(:bar, Smith.box(2, 10, 6, at: {20, 0, 1.5}))
  |> Assembly.joint(:rail, on: :base, at: Smith.Plane.yz())
  |> Assembly.joint(:floor, on: :base)
  |> Assembly.joint(:drive, on: :cart, at: Smith.Plane.yz())
  |> Assembly.joint(:lift, on: :bar)
  |> Assembly.connect(:drive, to: :rail, kind: :linear, limits: [offset: {0, 30}])
  |> Assembly.connect(:lift, to: :floor, kind: :linear, limits: [offset: {0, 8}])

gate = Smith.Case.evaluate!(frame)
question = [minimum: 0.25, tolerance: 1.0e-6, resolution: 0.25]

in_order =
  Smith.Motion.new()
  |> Smith.Motion.move([lift: 6], name: "Lift the bar")
  |> Smith.Motion.move([drive: 24], name: "Drive through")

at_once = Smith.Motion.move(Smith.Motion.new(), [lift: 6, drive: 24], name: "Both at once")
{:ok, ordered} = Smith.Inspection.sequence(gate, in_order, question)
{:ok, hasty} = Smith.Inspection.sequence(gate, at_once, question)

{:ok, _} =
  Smith.Review.export(gate,
    sequence: ordered,
    scenes: [[name: "Bar up", pose: [lift: 6]]],
    variants: [{"Both at once", {gate, sequence: hasty}}],
    path: Path.join(dir, "Sequence.html")
  )

# Problems at the ends of phases, exclusions, and a joint with an awkward name.
yard =
  frame
  |> Assembly.part(:post, Smith.box(2, 2, 6, at: {32, 4, 1.5}))
  |> Assembly.part(:flag, Smith.box(2, 2, 2, at: {0, 0, 9}))
  |> Assembly.joint(:constructor, on: :flag)
  |> Assembly.connect(:constructor, to: :floor, kind: :linear, limits: [offset: {0, 5}])
  |> Smith.Case.evaluate!()

sequence = fn motion ->
  {:ok, report} = Smith.Inspection.sequence(yard, motion, question)
  report
end

short =
  Smith.Motion.move(Smith.Motion.new(), [drive: 10],
    name: "Stop short",
    engage: [cart: :bar, cart: :post]
  )

forced =
  Smith.Motion.new()
  |> Smith.Motion.move([drive: 15], name: "Force it", ignore: [bar: :cart])
  |> Smith.Motion.move([drive: 16], name: "Carry on")

idle = Smith.Motion.move(Smith.Motion.new(), [drive: 0], name: "Wait")

{:ok, _} =
  Smith.Review.export(yard,
    sequence: sequence.(short),
    controls: [:constructor],
    variants: [
      {"Forced", {yard, sequence: sequence.(forced)}},
      {"Idle", {yard, sequence: sequence.(idle)}}
    ],
    path: Path.join(dir, "Awkward.html")
  )

# Two instances of one material part on a slide, beside a plain part.
tile =
  Smith.Part.new(:tile)
  |> Smith.Part.region(:base, Smith.box(10, 8, 2),
    material: Smith.Material.new(:navy, color: "#123456")
  )
  |> Smith.Part.region("cap <b>", Smith.box(10, 8, 1, at: {0, 0, 2}),
    material: Smith.Material.new(:red, color: "#E02020")
  )

{:ok, _} =
  Assembly.new(:tiles)
  |> Assembly.part(:rail, Smith.box(40, 8, 1, at: {0, 0, -1}))
  |> Assembly.part(:first, tile, exploded_offset: {0, 0, 8})
  |> Assembly.part(:second, tile,
    rotation: {{0, 0, 1}, 90},
    position: {40, 0, 0},
    exploded_offset: {0, 0, 16}
  )
  |> Assembly.attach(:first,
    on: :rail,
    at: Smith.Plane.yz(),
    kind: :linear,
    limits: [offset: {0, 20}]
  )
  |> Smith.Review.export(
    path: Path.join(dir, "Tiles.html"),
    title: "Two-color tiles",
    views: [:installed, :exploded, :front, :top],
    controls: [first: [label: "Travel"]]
  )
