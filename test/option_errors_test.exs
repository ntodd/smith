defmodule Smith.OptionErrorsTest do
  # OCEx serializes kernel calls, so running this beside other geometry tests
  # only spends its timeouts, and theirs, waiting for each other.
  use ExUnit.Case, async: false
  alias Smith.{Assembly, Calibration, Drawing, Error, Inspection, Measure, Motion}
  alias Smith.{Print, PrintPlacement, PrintProfile, Render, Review, Sketch, Support, SVG, Text}

  @moduletag :tmp_dir
  @svg ~s(<svg xmlns="http://www.w3.org/2000/svg" width="4mm" height="4mm" viewBox="0 0 4 4"><rect width="4" height="4"/></svg>)

  defp font do
    {:ok, font} = Smith.Font.load(Path.expand("../priv/fonts/Graduate-Regular.ttf", __DIR__))
    font
  end

  defp block, do: Smith.box(4, 4, 4)

  defp hinge(opts \\ []) do
    Assembly.new(:hinge)
    |> Assembly.part(:base, Smith.box(10, 10, 1))
    |> Assembly.part(:arm, Smith.box(8, 2, 1, at: {0, 0, 2}))
    |> Assembly.joint(:pivot, on: :base)
    |> Assembly.joint(:pin, on: :arm)
    |> Assembly.connect(:pin, [to: :pivot, kind: :revolute] ++ opts)
  end

  # Every public function that reads options, with a good set and one bad value.
  defp functions(dir) do
    {:ok, block} = Smith.evaluate(block())
    {:ok, hinge} = Smith.evaluate(hinge())
    {:ok, drawing} = Drawing.new(block)
    {:ok, width} = Measure.extent(block, :x)
    {:ok, report} = Inspection.run(%{block: block})
    {:ok, bridges} = Inspection.bridges(block)
    {:ok, asset} = SVG.from_binary(@svg)
    {:ok, text} = Text.layout(Text.new("A", font: font(), size: 5))
    {:ok, art} = SVG.layout(SVG.new(asset))
    turn = Motion.new() |> Motion.move(pin: 10)

    slide = [direction: {1, 0, 0}, distance: 5, against: [Smith.box(1, 1, 1, at: {20, 0, 0})]]
    {:ok, travel} = Inspection.travel(block, slide ++ [tolerance: 0, resolution: 1])
    {:ok, sequence} = Inspection.sequence(hinge, turn, tolerance: 1.0e-6, resolution: 0.5)

    [
      {:run, &Inspection.run(%{block: block}, &1), [], profile: :pla},
      {:thickness, &Inspection.thickness(block, &1),
       [within: {{0, 0, 0}, {4, 4, 4}}, minimum: 1, resolution: 1], minimum: -1},
      {:printability, &Inspection.printability(block, &1), [], profile: :pla},
      {:orientations, &Inspection.orientations(block, &1), [], candidates: []},
      {:bridges, &Inspection.bridges(block, &1), [], profile: :pla},
      {:travel, &Inspection.travel(block, &1), slide ++ [tolerance: 0, resolution: 1],
       resolution: 0},
      {:travel_pose, &Inspection.travel_pose(travel, &1), [at: 1], at: :never},
      {:sequence, &Inspection.sequence(hinge, turn, &1), [tolerance: 0, resolution: 1],
       tolerance: -1},
      {:sequence_pose, &Inspection.sequence_pose(sequence, &1), [phase: 1, progress: 0.5],
       progress: 2},
      {:interference, &Inspection.interference(travel, &1), [at: 1], at: :never},
      {:pocket, &Inspection.pocket(Smith.box(9, 9, 9), Smith.box(2, 2, 2, at: {3, 3, 7}), &1),
       [resolution: 1, method: :sampled], minimum_floor: -1},
      {:topology, &Inspection.topology(block, :faces, &1), [], limit: 0},
      {:inspection_write, &Inspection.write(report, dir, &1), [], views: :front},
      {:thickness_at, &Measure.thickness_at(block, &1), [point: {0, 2, 2}, mode: :normal],
       point: :middle},
      {:distance, &Measure.distance(block, {:face_center, :all}, {:face_center, :all}, &1), [],
       axis: :w},
      {:drawing, &Drawing.new(block, &1), [], tangents: 1},
      {:dimension, &Drawing.dimension(drawing, width, &1), [], precision: 9},
      {:polylines, &Drawing.polylines(drawing, &1), [], tolerance: 0},
      {:drawing_svg, &Drawing.svg(drawing, &1), [], padding: -1},
      {:drawing_dxf, &Drawing.dxf(drawing, &1), [], hidden: 1},
      {:drawing_write, &Drawing.write(drawing, Path.join(dir, "a.svg"), &1), [], stroke_width: 0},
      {:render, &Render.png(block, &1), [], width: 4},
      {:review, &Review.export(block, &1), [path: Path.join(dir, "r.html")], edges: 1},
      {:export, &Smith.export(block, dir, &1), [name: "ok"], formats: [:gif]},
      {:export, &Smith.export(hinge, dir, &1), [name: "ok"], tolerance: 0},
      {:print, &Print.new(block, &1), [], profile: :pla},
      {:export, &Print.export(Print.new(block), dir, &1), [name: "ok"], formats: [:step]},
      {:print_placement, &PrintPlacement.resolve(block.shape, &1), [], on_bed: 1},
      {:print_profile, &PrintProfile.new(:shop, &1), [], nozzle_diameter: 0},
      {:print_profile, &PrintProfile.override(PrintProfile.preset(:pla), &1), [],
       maximum_overhang: 91},
      {:support, &Support.post(&1), [from: {0, 0, 0}, to: {0, 0, 9}, diameter: 4], diameter: 0},
      {:support_generate, &Support.generate(block, &1), [from: bridges], strategy: :tree},
      {:support_removal, &Support.removal(block, &1),
       [direction: {0, 0, 1}, against: Smith.box(1, 1, 1, at: {9, 9, 9})], volume_tolerance: -1},
      {:clearance_ladder, &Calibration.clearance_ladder(&1), [], fit: :loose},
      {:coupon, &Calibration.coupon(:bridge, &1), [], range: []},
      {:spread, &Calibration.spread([5.9, 5.8, 5.9], &1), [modeled: 6], modeled: 0},
      {:tolerance, &Smith.Tolerance.analyze([a: {1, 0.1}], fn _ -> %{gap: 1} end, &1),
       [assume: :worst_at_limits, requirements: [gap: [minimum: 0]]], max_evaluations: 0},
      {:font, &Smith.Font.from_binary(font().bytes, &1), [], face_index: -1},
      {:text_layout, &Text.layout(Text.new("A", &1)), [font: font(), size: 5], language: 1},
      {:text_fit, &Text.fit(Text.new("A", font: font(), size: 5), {9, 9}, &1), [], margin: -1},
      {:text_validate, &Text.validate(text, &1), [within: {{-9, -9}, {9, 9}}], margin: -1},
      {:text_write, &Text.write(text, dir, &1), [], width: 1},
      {:svg_layout, &SVG.layout(SVG.new(asset, &1)), [], mode: :neon},
      {:svg_fit, &SVG.fit(SVG.new(asset), {9, 9}, &1), [], margin: -1},
      {:svg_outline, &SVG.outline_svg(art, &1), [], tolerance: 0},
      {:svg_write, &SVG.write(art, dir, &1), [], width: 1},
      {:svg_inlay, &SVG.inlay(block, SVG.new(asset), &1),
       [
         name: "a",
         base_material: Smith.Material.new(:a, color: "#000000"),
         depth: 1,
         materials: %{}
       ], depth: 0}
    ]
  end

  test "names an unknown, repeated and invalid option in every public function", %{tmp_dir: dir} do
    for {operation, call, good, [{key, _}] = bad} <- functions(dir) do
      expect = fn opts, option ->
        result = call.(opts)

        assert {:error, %Error{operation: ^operation, reason: :invalid_options} = error} = result,
               "#{operation} #{inspect(opts)}: #{inspect(result, limit: 5)}"

        assert error.option == option, "#{operation}: #{inspect(error)}"
      end

      expect.(good ++ [nope: 1], {:unknown, :nope})
      expect.(Keyword.merge(good, bad), {:invalid, key})
      expect.(Keyword.merge(good, bad) ++ bad, {:duplicate, key})
      expect.(:bad, nil)
      expect.([{:broken, 1} | :tail], nil)
    end
  end

  # Tracing collects each function's real option names, so a new option is covered
  # without being listed here.
  test "a malformed value never raises and is blamed on its own option", %{tmp_dir: dir} do
    parent = self()
    Code.ensure_loaded!(Smith.Options)
    collector = start_supervised!({Task, fn -> collect(parent, []) end})
    :erlang.trace(self(), true, [:call, {:tracer, collector}])
    :erlang.trace_pattern({Smith.Options, :names, 2}, true, [:local])
    on_exit(fn -> :erlang.trace_pattern({Smith.Options, :names, 2}, false, [:local]) end)

    for {operation, call, good, _} <- functions(dir) do
      call.(good)
      keys = option_names(collector)
      assert keys != [], "#{operation} checked no options"

      for key <- [nil | keys],
          value <- [nil, [:a | :b], [[:a | :b]], {1, :a}, %{1 => 2}, 1.0e308, 10 ** 350] do
        case call.(Keyword.put(good, key, value)) do
          {:error, %Error{reason: :invalid_options} = error} ->
            assert error.operation != nil, "#{operation} #{key}: #{inspect(error)}"

            assert match?({_, ^key}, error.option) or
                     {key, error.option} == {:neck_height, {:missing, :neck_width}},
                   "#{operation} #{key} #{inspect(value)}: #{inspect(error)}"

          {:error, reason} ->
            # Reasons such as :invalid_plane already say which value is wrong.
            assert reason not in [:invalid_options, :invalid_argument],
                   "#{operation} #{key} #{inspect(value)}"

          _ ->
            assert key != nil, "#{operation} ignored an unknown option"
        end
      end

      option_names(collector)
    end
  end

  defp option_names(collector) do
    delivered = :erlang.trace_delivered(self())
    assert_receive {:trace_delivered, _, ^delivered}
    send(collector, :names)
    assert_receive {:names, names}
    names
  end

  defp collect(parent, names) do
    receive do
      {:trace, _, :call, {_, :names, [_, rules]}} ->
        collect(parent, Enum.uniq(names ++ Enum.map(rules, &rule_name/1)))

      :names ->
        send(parent, {:names, names})
        collect(parent, [])
    end
  end

  defp rule_name({name, _}), do: name
  defp rule_name(name), do: name

  test "names a missing option" do
    slide = [direction: {1, 0, 0}, distance: 5]
    turn = Motion.new() |> Motion.move(pin: 10)
    window = [within: {{0, 0, 0}, {4, 4, 4}}]

    for {operation, key, result} <- [
          {:travel, :against, Inspection.travel(block(), slide ++ [tolerance: 0, resolution: 1])},
          {:travel, :resolution,
           Inspection.travel(block(), slide ++ [against: [block()], tolerance: 0])},
          {:travel, :distance,
           Inspection.travel(block(), direction: {1, 0, 0}, against: [block()], resolution: 1)},
          {:sequence, :resolution, Inspection.sequence(hinge(), turn, tolerance: 0)},
          {:thickness, :minimum, Inspection.thickness(block(), window)},
          {:thickness_at, :point, Measure.thickness_at(block(), [])},
          {:review, :path, Review.export(block(), [])},
          {:export, :name,
           with({:ok, r} <- Smith.evaluate(block()), do: Smith.export(r, "x", []))},
          {:spread, :modeled, Calibration.spread([1, 2, 3], [])},
          {:support, :diameter, Support.post(from: {0, 0, 0}, to: {0, 0, 9})},
          {:tolerance, :requirements,
           Smith.Tolerance.analyze([a: {1, 0.1}], & &1, assume: :worst_at_limits)}
        ] do
      assert {:error, %Error{operation: ^operation, option: {:missing, ^key}}} = result
    end
  end

  test "a modeling step keeps its position and names the option" do
    high = Smith.Plane.xy(offset: 5)

    for {recipe, step, operation, option} <- [
          {Smith.box(1, 1, 1, color: 1), 1, :box, {:unknown, :color}},
          {Smith.box(1, 1, 1, at: 3), 1, :box, {:invalid, :at}},
          {block() |> Smith.hole(on: :top, through: :all), 2, :hole, {:missing, :diameter}},
          {block() |> Smith.hole(on: :top, through: :all, diameter: 0), 2, :hole,
           {:invalid, :diameter}},
          {block() |> Smith.fillet(edges: :all), 2, :fillet, {:missing, :radius}},
          {block() |> Smith.fillet(edges: :all, radius: 1, size: 2), 2, :fillet,
           {:unknown, :size}},
          {block() |> Smith.chamfer(edges: :all), 2, :chamfer, {:missing, :distance}},
          {block() |> Smith.shell(thickness: 1), 2, :shell, {:missing, :openings}},
          {block() |> Smith.draft(faces: :all, neutral: :xy), 2, :draft, {:missing, :angle}},
          {block() |> Smith.offset(1, join: :bad), 2, :offset, {:invalid, :join}},
          {block() |> Smith.split(:xy, keep: :top), 2, :split, {:invalid, :keep}},
          {Smith.loft([Sketch.circle(1), Sketch.circle(1, on: high)], rule: true), 1, :loft,
           {:unknown, :rule}},
          {block() |> Smith.pocket(block(), distance: 1), 2, :pocket, {:unknown, :distance}},
          {block() |> Smith.hole(on: :top, diameter: 1, through: :all, depth: 1), 2, :hole,
           {:conflict, :depth}},
          {block()
           |> Smith.pocket(block(), direction: {0, 0, 1}, removal_direction: {0, 0, 1}), 2,
           :pocket, {:conflict, :removal_direction}},
          {Smith.clearance_envelope(block(), direction: {0, 0, 1}), 1, :clearance_envelope,
           {:missing, :distance}}
        ] do
      assert {:error, %Error{step: ^step, operation: ^operation} = error} = Smith.evaluate(recipe)
      assert {error.reason, error.option} == {:invalid_options, option}
    end
  end

  test "an error inside a cutting tool keeps both steps" do
    tool = Smith.box(1, 1, 1) |> Smith.hole(diameter: 1, dept: 1)
    recipe = block() |> Smith.cut(tool)

    assert {:error, %Error{step: 2, operation: :cut, option: nil, reason: inner}} =
             Smith.evaluate(recipe)

    assert %Error{step: 2, operation: :hole, option: {:unknown, :dept}} = inner
  end

  test "assembly definitions name the part or joint and the option" do
    part = &(Assembly.new(:a) |> Assembly.part(:lid, block(), &1))

    for {recipe, operation, part, option} <- [
          {part.(positon: {0, 0, 0}), :assembly, :lid, {:unknown, :positon}},
          {part.(position: 3), :assembly, :lid, {:invalid, :position}},
          {part.(print: [on_bed: 1]), :assembly, :lid, {:invalid, :on_bed}},
          {part.([]) |> Assembly.joint(:pin, at: :xy), :joint, "pin", {:missing, :on}},
          {part.([]) |> Assembly.joint(:pin, on: :lid, up: 1), :joint, "pin", {:unknown, :up}},
          {hinge(angel: 3), :connect, "pin", {:unknown, :angel}},
          {hinge(angle: :wide), :connect, "pin", {:invalid, :angle}},
          {hinge(limits: [angle: {3, 1}]), :connect, "pin", {:invalid, :limits}},
          {hinge(offset: 1), :connect, "pin", {:unknown, :offset}}
        ] do
      assert {:error, %Error{operation: ^operation, part: ^part} = error} = Smith.evaluate(recipe)
      assert {error.reason, error.option} == {:invalid_options, option}
    end
  end

  test "a printed part names the region and the option" do
    red = Smith.Material.new(:red, color: "#ff0000")
    part = Smith.Part.new(:tag, volume_tolerance: -1)

    assert {:error, %Error{operation: :part, option: {:invalid, :volume_tolerance}}} =
             part |> Smith.Part.region(:body, block(), material: red) |> Smith.evaluate()

    assert {:error, %Error{operation: :region, part: "body", option: {:missing, :material}}} =
             Smith.Part.new(:tag) |> Smith.Part.region(:body, block(), []) |> Smith.evaluate()
  end

  test "options that exclude each other name the one to drop" do
    slide = [direction: {1, 0, 0}, distance: 5, against: [block()], tolerance: 0, resolution: 1]

    assert {:error, %Error{operation: :travel, option: {:conflict, key}}} =
             Inspection.travel(block(), slide ++ [angle: 3, origin: {0, 0, 0}, axis: {0, 0, 1}])

    assert key in [:angle, :origin, :axis, :direction, :distance]

    assert {:error, %Error{operation: :thickness_at, option: {:conflict, :normal}}} =
             Measure.thickness_at(block(),
               point: {0, 2, 2},
               direction: {1, 0, 0},
               normal: {1, 0, 0}
             )
  end

  test "a cause that spans two options names the one that was given" do
    post = [from: {0, 0, 0}, to: {0, 0, 10}]
    web = [from: {0, 0, 0}, to: {0, 0, 1}, width: 10]

    for {kind, opts, key} <- [
          {:post, post ++ [diameter: 4, contact_gap: 11], :contact_gap},
          {:post, post ++ [diameter: 4, neck_width: 1, neck_height: 10], :neck_height},
          {:web, web ++ [thickness: 1], :thickness},
          {:web, Keyword.merge(web, to: {0, 0, 10}, width: 200), :width},
          {:web, Keyword.merge(web, to: {0, 0, 10}, pillars: 60), :pillars},
          {:web, Keyword.merge(web, to: {0, 0, 10}, width: 1, pillars: 2), :width},
          {:post, [from: {0, 0, 0}, to: {0, 0, 0.1}, diameter: 4], :to},
          {:post, [from: {0, 0, 0}, to: {0, 0, 0.3}, diameter: 4, neck_width: 1], :to}
        ] do
      assert {:error, %Error{operation: :support, option: {:invalid, ^key}}} =
               apply(Support, kind, [opts])
    end

    turn = [joint: :pin, against: [:base], resolution: 1, tolerance: 0]

    assert {:error, %Error{operation: :travel, option: {:invalid, :angle}}} =
             Inspection.travel(hinge(), turn ++ [angle: {0, 1.0e101}])

    assert {:error, %Error{option: {:duplicate, :angle}}} =
             Inspection.travel(block(), direction: {1, 0, 0}, angle: 1, angle: 2)
  end

  test "a selector names its own option when it is the argument" do
    wrong = Smith.Selector.length(1, tolernace: 1)

    for {operation, result} <- [
          {:radius, Measure.radius(block(), wrong)},
          {:diameter, Measure.diameter(block(), wrong)},
          {:angle, Measure.angle(block(), wrong, wrong)},
          {:distance, Measure.distance(block(), {:edge_start, wrong}, {:edge_end, wrong})},
          {:edges, block() |> Smith.evaluate() |> elem(1) |> Smith.edges(wrong)}
        ] do
      assert {:error, %Error{operation: ^operation, option: {:unknown, :tolernace}}} = result
    end

    for nested <- [Smith.Selector.exclude(wrong), Smith.Selector.any_of([:all, wrong])] do
      assert {:error, %Error{operation: :radius, option: {:unknown, :tolernace}}} =
               Measure.radius(block(), nested)
    end

    # In a recipe step the option that holds the selector is the one to look at.
    assert {:error, %Error{operation: :fillet, option: {:invalid, :edges}}} =
             block() |> Smith.fillet(edges: wrong, radius: 1) |> Smith.evaluate()
  end

  test "values too extreme to calculate with are wrong options" do
    sink = [on: :top, diameter: 1, sink_diameter: 2, through: :all, angle: 1.0e-320]
    text = Text.new("A", font: font(), size: 5)

    for {result, key} <- [
          {block() |> Smith.countersink(sink) |> Smith.evaluate(), :angle},
          {Assembly.new(:a)
           |> Assembly.part(:lid, block(), rotation: {{1.0e308, 0, 0}, 0})
           |> Smith.evaluate(), :rotation},
          {Text.validate(text, within: {{-1.0e308, 0}, {1.0e308, 1}}), :within}
        ] do
      assert {:error, %Error{option: {:invalid, ^key}}} = result
    end

    assert {:error, %Error{reason: :invalid_options}} =
             Measure.radius(block(), Smith.Selector.length(10 ** 350))

    assert {:error, %Error{option: {:invalid, :at}}} =
             Sketch.circle(1, at: {10 ** 350, 0}) |> Smith.extrude(1) |> Smith.evaluate()

    {:ok, result} = Smith.evaluate(block())

    for wrong <- [
          print_rotation: {{0, 0, 1}, 10 ** 350},
          print_offset: {10 ** 350, 0, 0},
          display_offset: {0, 0, 1.0e308}
        ] do
      assert {:error, %Error{operation: :export, option: {:invalid, key}}} =
               Smith.export(result, "unused", [{:name, "a"}, wrong])

      assert key == elem(wrong, 0)
    end

    assert {:error, %Error{operation: :export}} =
             Smith.Export.write_many([{result, name: "a"} | :tail], "unused")

    far = {{0, 0, 0}, {10 ** 350, 1, 1}}

    assert {:ok, %{checks: [%{reason: :invalid_bounds}]}} =
             Inspection.run(%{a: result}, checks: [{:bounds, :a, far, tolerance: 0}])

    huge = [minimum: 1, tolerance: 10 ** 350]

    assert {:ok, %{checks: [%{status: :error, option: {:invalid, :tolerance}}]}} =
             Inspection.run(%{a: block(), b: block()}, checks: [{:clearance, :a, :b, huge}])
  end

  test "a replayed report still has to be plausible" do
    slide = [direction: {1, 0, 0}, distance: 5, against: [Smith.box(1, 1, 1, at: {20, 0, 0})]]
    {:ok, travel} = Inspection.travel(block(), slide ++ [tolerance: 0, resolution: 1])
    outside = put_in(travel.minimum_clearance.at, 7)

    assert {:error, %Error{option: {:invalid, :at}}} =
             Inspection.travel_pose(outside, at: :minimum_clearance)

    turn = Motion.new() |> Motion.move(pin: 10)
    {:ok, sequence} = Inspection.sequence(hinge(), turn, tolerance: 1.0e-6, resolution: 0.5)
    missing = put_in(sequence.minimum_clearance.phase, 999)

    assert {:error, %Error{option: {:invalid, :at}}} =
             Inspection.sequence_pose(missing, at: :minimum_clearance)
  end

  test "one bad bundle in a batch is named", %{tmp_dir: dir} do
    {:ok, block} = Smith.evaluate(block())

    for wrong <- [[print_rotation: 3], [tolerance: 0], [formats: [:gif]]] do
      assert {:error, %Error{operation: :export, part: "b", option: {:invalid, _}}} =
               Smith.Export.write_many([{block, name: "a"}, {block, [name: "b"] ++ wrong}], dir)
    end
  end

  test "a preview raises the message" do
    assert_raise RuntimeError,
                 "cannot render Smith preview: unknown option :typo",
                 fn -> Smith.Kino.render(block(), typo: true) end
  end

  test "a motion phase names the option" do
    motion = Motion.new() |> Motion.move([pin: 3], nam: "Open")
    opts = [tolerance: 0, resolution: 1]

    assert {:error, %Error{operation: :move, step: 1, option: {:unknown, :nam}}} =
             Inspection.sequence(hinge(), motion, opts)
  end

  test "a check in a report names the option and keeps its reason atom" do
    {:ok, report} =
      Inspection.run(%{a: block(), b: Smith.box(1, 1, 1, at: {9, 0, 0})},
        checks: [
          {:clearance, :a, :b, minimum: 1},
          {:clearance, :a, :b, minimum: -1, tolerance: 0},
          {:topology, :a, :faces, []},
          {:wall_thickness, :a, minimum: 1},
          {:travel, :a, [:b], direction: {1, 0, 0}, distance: 1, tolerance: 0},
          {:first_contact, :a, :b, direction: {1, 0, 0}, distance: 9, tolerance: 0}
        ]
      )

    assert Enum.map(report.checks, &{&1.reason, &1.option}) == [
             {:invalid_options, {:missing, :tolerance}},
             {:invalid_options, {:invalid, :minimum}},
             {:invalid_options, {:missing, :expected}},
             {:invalid_options, {:missing, :tolerance}},
             {:invalid_options, {:missing, :resolution}},
             {:invalid_options, {:missing, :expected}}
           ]

    {:ok, json} = Inspection.json(report)

    assert %{"reason" => "invalid_options", "option" => ["missing", "tolerance"]} =
             hd(JSON.decode!(json)["checks"])
  end

  test "messages say what to change" do
    for {error, text} <- [
          {%Error{operation: :travel, reason: :invalid_options, option: {:missing, :against}},
           "travel: missing option :against"},
          {%Error{
             operation: :hole,
             step: 3,
             reason: :invalid_options,
             option: {:unknown, :depht}
           }, "hole (step 3): unknown option :depht"},
          {%Error{
             operation: :connect,
             part: "pin",
             reason: :invalid_options,
             option: {:invalid, :angle}
           }, "connect pin: invalid value for option :angle"},
          {%Error{operation: :travel, reason: :invalid_options, option: {:duplicate, :angle}},
           "travel: option :angle is given twice"},
          {%Error{operation: :hole, reason: :invalid_options, option: {:conflict, :depth}},
           "hole: option :depth cannot be combined with the others given"},
          {%Error{operation: :assembly, part: {:bad, 1}, reason: :invalid_part_name},
           "assembly {:bad, 1}: invalid part name"},
          {%Error{operation: :travel, reason: :invalid_options}, "travel: invalid options"},
          {%Error{operation: :fillet, step: 2, reason: :selection_count_mismatch},
           "fillet (step 2): selection count mismatch"},
          {%Error{
             operation: :cut,
             step: 2,
             reason: %Error{operation: :box, step: 1, reason: :invalid_argument}
           }, "cut (step 2): box (step 1): invalid argument"}
        ] do
      assert Error.message(error) == text
    end
  end

  test "a failed assertion names the option" do
    error =
      assert_raise ExUnit.AssertionError, fn ->
        Smith.Case.assert_travel(block(), direction: {1, 0, 0}, distance: 3, resolution: 1)
      end

    assert error.message =~ ":against"
  end
end
