defmodule Smith.OverlappingSolidsTest do
  use ExUnit.Case, async: false
  alias Smith.{Error, Inspection, Plane, Support}
  @moduletag :tmp_dir

  @cube Smith.box(10, 10, 10)
  # Shares 2 mm with the cube, 200 mm³.
  @shifted Smith.box(10, 10, 10, at: {8, 0, 0})
  @overlapping Smith.compound([@cube, @shifted])

  @bar Smith.box(40, 2, 2, at: {-10, 4, 4})
  @block Smith.box(40, 20, 20, at: {-5, -5, -5})
  @plate Smith.box(30, 10, 2, at: {0, 0, -2})
  @away Smith.box(1, 1, 1, at: {0, 0, 50})

  setup do
    Smith.IncrementalCache.clear()
    on_exit(&Smith.IncrementalCache.clear/0)
  end

  describe "solids that overlap" do
    test "are refused as the body of every operation that ends in a Boolean" do
      bars = for z <- [1, 4, 7], do: Smith.box(40, 2, 1, at: {-10, 4, z})
      pilot = [on: Plane.xy(z: 10), at: {5, 5}, diameter: 2]

      operations = [
        cut: &Smith.cut(&1, @bar),
        cut: &Smith.cut(&1, bars),
        cut_many: &apply(Smith, :cut_many, [&1, bars]),
        fuse: &Smith.fuse(&1, @plate),
        fuse: &Smith.fuse(&1, [@plate | bars]),
        fuse_many: &apply(Smith, :fuse_many, [&1, bars]),
        common: &Smith.common(&1, @bar),
        split: &Smith.split(&1, Plane.xy(z: 5), keep: :positive),
        split: &Smith.split(&1, Plane.xy(z: 5), keep: :negative),
        split: &Smith.split(&1, Plane.xy(z: 5), keep: :both),
        section: &Smith.section(&1, Plane.xy(z: 5)),
        hole: &Smith.hole(&1, [through: :all] ++ pilot),
        hole: &Smith.hole(&1, [depth: 3] ++ pilot),
        counterbore:
          &Smith.counterbore(&1, [through: :all, bore_diameter: 4, bore_depth: 1] ++ pilot),
        countersink: &Smith.countersink(&1, [through: :all, sink_diameter: 4] ++ pilot),
        pocket: &Smith.pocket(&1, Smith.box(4, 4, 4, at: {3, 3, 6}))
      ]

      for {name, operation} <- operations do
        assert {:error, %Error{step: 2, operation: ^name, reason: :overlapping_solids}} =
                 @overlapping |> operation.() |> Smith.evaluate()
      end
    end

    test "are refused in a tool, at the step of that tool" do
      for {operation, name} <- [{&Smith.cut/2, :cut}, {&Smith.fuse/2, :fuse}] do
        assert {:error, %Error{step: 2, operation: ^name, reason: :overlapping_solids}} =
                 @block |> operation.(@overlapping) |> Smith.evaluate()

        tools = [@bar, @away, @overlapping, @plate]

        assert {:error, %Error{step: 4, operation: ^name, reason: :overlapping_solids}} =
                 @block |> operation.(tools) |> Smith.evaluate()
      end

      assert {:error, %Error{step: 2, operation: :common, reason: :overlapping_solids} = error} =
               @block |> Smith.common(@overlapping) |> Smith.evaluate()

      assert Error.message(error) == "common (step 2): overlapping solids"
    end

    test "are found wherever they lie and however they got there" do
      small = Smith.box(4, 4, 4)
      ball = Smith.sphere(5)

      compounds = [
        inside: Smith.compound([@cube, Smith.translate(small, {3, 3, 3})]),
        flush_inside: Smith.compound([@cube, small]),
        same_place: Smith.compound([@cube, @cube]),
        corner: Smith.compound([@cube, Smith.translate(@cube, {9.9, 9.9, 9.9})]),
        crossing: Smith.compound([@cube, Smith.box(30, 2, 2, at: {-10, 4, 4})]),
        curved: Smith.compound([ball, Smith.translate(ball, {8, 0, 0})]),
        last_of_many:
          Smith.compound(
            for(i <- 1..4, do: Smith.translate(@cube, {i * 20, 0, 0})) ++
              [Smith.translate(@cube, {85, 5, 5})]
          ),
        nested: Smith.compound([Smith.compound([@cube]), Smith.compound([@shifted])]),
        moved: Smith.translate(@overlapping, {1, 2, 3}),
        turned: Smith.rotate(@overlapping, {1, 2, 3}, 40),
        mirrored: Smith.mirror(@overlapping, Plane.yz()),
        extruded: Smith.compound([square(0), square(8)]) |> Smith.extrude({0, 0, 10}),
        # They are 0.5 µm apart until the coordinates get too large for that.
        moved_too_far:
          Smith.sphere(5.0005)
          |> Smith.fuse(Smith.sphere(5.0005, at: {10.0015, 0, 0}))
          |> Smith.translate({2 ** 44, 0, 0})
          |> Smith.translate({-(2 ** 44), 0, 0}),
        offset: Smith.compound([@cube, Smith.translate(@cube, {11, 0, 0})]) |> Smith.offset(1)
      ]

      tool = Smith.box(200, 1, 1, at: {-50, 5, 5})

      for {name, compound} <- compounds do
        assert reason(Smith.cut(compound, tool)) == :overlapping_solids, "#{name} as a body"
        assert reason(Smith.cut(@block, compound)) == :overlapping_solids, "#{name} as a tool"

        # The compound itself and moving it stay available.
        assert {:ok, _} = compound |> Smith.translate({1, 0, 0}) |> Smith.evaluate()
      end
    end

    test "are reported before anything that is wrong with the tools or the face to drill" do
      loose = Smith.compound([@cube, Smith.translate(@cube, {10, 0, 0}), square(50)])

      for tools <- [[loose], [loose, @bar, @plate]] do
        assert {:error, %Error{step: 2, reason: :overlapping_solids}} =
                 @overlapping |> Smith.fuse(tools) |> Smith.evaluate()
      end

      top = Smith.hole(@overlapping, on: :top, diameter: 2, through: :all)
      assert reason(top) == :overlapping_solids
    end

    test "are refused in an evaluated result and an imported file", %{tmp_dir: dir} do
      assert {:ok, pair} = Smith.evaluate(@overlapping)
      path = Path.join(dir, "pair.step")
      assert {:ok, _} = Smith.export(pair, path)

      for recipe <- [Smith.from_result(pair), Smith.from_step(path)],
          model <- [Smith.cut(recipe, @bar), Smith.cut(@block, recipe)] do
        assert {:error, %Error{step: 2, operation: :cut, reason: :overlapping_solids}} =
                 Smith.evaluate(model)
      end
    end

    # A vendor file can place one component twice, at the same spot or shifted.
    test "are refused when an imported assembly repeats a component", %{tmp_dir: dir} do
      source = File.read!(Path.expand("fixtures/step/assembly.step", __DIR__))

      for {name, from, to} <- [
            {"shifted", "(10.,0.,0.)", "(0.5,0.,0.)"},
            {"repeated", "#380 = ITEM_DEFINED_TRANSFORMATION('','',#11,#19)",
             "#380 = ITEM_DEFINED_TRANSFORMATION('','',#11,#15)"}
          ] do
        assert source =~ from
        path = Path.join(dir, "#{name}.step")
        File.write!(path, String.replace(source, from, to))

        cut = path |> Smith.from_step() |> Smith.cut(Smith.box(9, 1, 1))
        assert reason(cut) == :overlapping_solids, name
      end
    end

    test "can be united or taken apart instead" do
      assert_volume(@cube |> Smith.fuse(@shifted) |> Smith.cut(@bar), 1800 - 72)
      assert_volume(Smith.cut(@block, [@cube, @shifted]), 16_000 - 1800)
      assert_volume(Smith.fuse(@cube, [@shifted, @plate]), 1800 + 600)

      assert {:ok, pair} = Smith.evaluate(@overlapping)
      assert {:ok, solids} = Smith.solids(pair)
      for solid <- solids, do: assert_volume(solid |> Smith.from_result() |> Smith.cut(@bar), 960)
    end
  end

  describe "solids that touch" do
    # Every kind of contact, each with the volume of the pair.
    @touching [
      face: {[@cube, Smith.box(10, 10, 10, at: {10, 0, 0})], 2000},
      part_of_a_face: {[@cube, Smith.box(8, 8, 8, at: {10, 3, 2})], 1512},
      edge: {[@cube, Smith.box(10, 10, 10, at: {10, 10, 0})], 2000},
      vertex: {[@cube, Smith.box(10, 10, 10, at: {10, 10, 10})], 2000},
      pin_in_hole:
        {[
           Smith.cut(@cube, Smith.cylinder(3, 12, at: {5, 5, -1})),
           Smith.cylinder(3, 10, at: {5, 5, 0})
         ], 1000},
      core_in_cavity:
        {[
           Smith.cut(@cube, Smith.box(6, 6, 6, at: {2, 2, 2})),
           Smith.box(6, 6, 6, at: {2, 2, 2})
         ], 1000}
    ]

    test "give the volume of each solid cut on its own, and stay apart" do
      rod = Smith.cylinder(1, 16, at: {8, 2, -2})
      block = Smith.box(30, 30, 30, at: {-10, -10, -10})

      for {name, {solids, total}} <- @touching, tool <- [@bar, rod] do
        pair = Smith.compound(solids)
        removed = solids |> Enum.map(&volume(Smith.common(&1, tool))) |> Enum.sum()
        assert removed > 1

        assert_volume(Smith.common(pair, tool), removed, name)
        assert_volume(Smith.common(tool, pair), removed, name)
        assert_volume(Smith.cut(pair, tool), total - removed, name)
        assert_volume(Smith.cut(tool, pair), volume(tool) - removed, name)
        assert_volume(Smith.cut(block, pair), 27_000 - total, name)

        # Neither a longer recipe nor a run of tools may fall back to the whole compound.
        assert_volume(pair |> Smith.cut(tool) |> Smith.common(tool), 0, name)

        assert_volume(
          Smith.cut(pair, [@away, tool, Smith.translate(@away, {5, 0, 0})]),
          total - removed,
          name
        )

        assert {:ok, whole} = Smith.evaluate(Smith.cut(pair, @away))
        assert {:ok, [_, _]} = OCEx.solids(whole.shape)
      end
    end

    test "are united by a fuse, in the body or in a tool" do
      for {name, {solids, total}} <- @touching do
        pair = Smith.compound(solids)
        plate = Smith.box(30, 30, 2, at: {-5, -5, -2})
        [first, second] = solids

        for recipe <- [
              Smith.fuse(pair, plate),
              Smith.fuse(plate, pair),
              Smith.fuse(pair, [plate, @away, Smith.translate(@away, {5, 0, 0})])
            ] do
          extra = if length(recipe.operations) > 2, do: 2, else: 0
          assert_volume(recipe, total + 1800 + extra, name)
        end

        assert {:ok, result} = pair |> Smith.fuse(plate) |> Smith.evaluate()
        assert {:ok, stepwise} = first |> Smith.fuse([second, plate]) |> Smith.evaluate()
        assert {:ok, area} = OCEx.area(result.shape)
        assert {:ok, expected} = OCEx.area(stepwise.shape)
        assert_in_delta area, expected, 1.0e-6, "#{name}"
      end
    end

    test "are divided one by one at a plane" do
      oblique = Plane.new(origin: {7, 5, 5}, normal: {1, 2, 1}, x_direction: {1, 0, -1})

      for {name, {solids, total}} <- @touching, plane <- [Plane.xy(z: 5), oblique] do
        pair = Smith.compound(solids)
        positive = &Smith.split(&1, plane, keep: :positive)
        kept = solids |> Enum.map(&volume(positive.(&1))) |> Enum.sum()

        assert_volume(positive.(pair), kept, name)
        assert_volume(Smith.split(pair, plane, keep: :negative), total - kept, name)
        assert_volume(Smith.split(pair, plane, keep: :both), total, name)

        area = solids |> Enum.map(&area(Smith.section(&1, plane))) |> Enum.sum()
        assert_in_delta area(Smith.section(pair, plane)), area, 1.0e-6, "#{name}"
      end
    end

    test "count a face or an edge that lies on the contact once" do
      stack = Smith.compound([@cube, Smith.box(6, 6, 6, at: {2, 2, 10})])
      sheet = Smith.section(Smith.box(20, 20, 20, at: {-5, -5, 0}), Plane.xy(z: 10))

      lines = [
        {Smith.line({5, 5, -5}, {5, 5, 25}), 16},
        {Smith.line({-5, 5, 10}, {25, 5, 10}), 10}
      ]

      # The smaller solid first, so that the rest of the larger face is left over.
      for body <- [stack, Smith.compound([Smith.box(6, 6, 6, at: {2, 2, 10}), @cube])] do
        assert_in_delta area(Smith.section(body, Plane.xy(z: 10))), 100, 1.0e-6
        # One region is one face, whatever solids it runs through.
        assert {:ok, :face} =
                 body |> Smith.section(Plane.yz(x: 5)) |> shape() |> OCEx.shape_type()

        assert_in_delta area(Smith.common(body, sheet)), 100, 1.0e-6
        assert_in_delta area(Smith.common(sheet, body)), 100, 1.0e-6

        for {line, inside} <- lines do
          assert_in_delta length_of(Smith.common(body, line)), inside, 1.0e-6
          assert_in_delta length_of(Smith.common(line, body)), inside, 1.0e-6
        end
      end
    end

    test "keep a face in the wall and a solid apart when one tool has both" do
      row = [@cube, Smith.translate(@cube, {10, 0, 0}), Smith.box(20, 10, 10, at: {0, 0, 10})]
      sheet = Smith.section(Smith.box(4, 4, 20, at: {3, 3, 0}), Plane.xy(z: 10))
      tool = Smith.compound([sheet, Smith.box(1, 1, 1, at: {5, 5, 15})])

      assert_in_delta area(Smith.common(Smith.compound(row), tool)), 16 + 6, 1.0e-6
    end

    test "take holes and pockets across the contact" do
      {solids, 1000} = @touching[:pin_in_hole]
      pair = Smith.compound(solids)
      on = Plane.xy(z: 10)
      circle = 4 * :math.pi()

      # The hole runs along the wall between the pin and its bore.
      through = [on: on, at: {8, 5}, diameter: 4, through: :all]
      assert_volume(Smith.hole(pair, through), 1000 - 10 * circle)

      assert_volume(
        Smith.hole(pair, Keyword.delete(through, :through) ++ [depth: 3]),
        1000 - 3 * circle
      )

      assert_volume(
        Smith.counterbore(pair,
          on: on,
          at: {5, 5},
          diameter: 4,
          depth: 5,
          bore_diameter: 8,
          bore_depth: 2
        ),
        1000 - 5 * circle - 2 * 12 * :math.pi()
      )

      row = for x <- [2, 5, 8], do: [on: on, at: {x, 5}, diameter: 2, through: :all]

      assert_volume(
        Enum.reduce(row, pair, &Smith.hole(&2, &1)),
        1000 - 3 * 10 * :math.pi()
      )

      assert_volume(Smith.pocket(pair, Smith.box(8, 4, 2, at: {1, 3, 7})), 1000 - 8 * 4 * 3)

      assert {:error, %Error{step: 2, operation: :hole, reason: :hole_misses_body}} =
               pair
               |> Smith.hole(on: on, at: {30, 5}, diameter: 2, through: :all)
               |> Smith.evaluate()
    end

    test "give the same revision when a recipe resumes from an earlier step" do
      {solids, _} = @touching[:core_in_cavity]
      calls = count_calls(:from_brep, 1)

      # The first cut leaves two solids that share an edge. The core shares nothing with
      # the cavity that it fills.
      quarters = for at <- [{0, 0, -1}, {5, 5, -1}], do: Smith.box(5, 5, 12, at: at)
      slot = Smith.box(1, 1, 20, at: {6, 1, -5})

      for body <- [@cube, Smith.compound(solids)] do
        Smith.IncrementalCache.clear()
        recipe = Smith.cut(body, [slot | quarters])
        longer = Smith.common(recipe, Smith.box(20, 8, 20, at: {-5, 1, -5}))
        assert {:ok, _} = Smith.evaluate(recipe)
        before = calls.()
        assert {:ok, resumed} = Smith.evaluate(longer)
        assert calls.() == before + 1

        Smith.IncrementalCache.clear()
        assert {:ok, fresh} = Smith.evaluate(longer)
        assert resumed.revision == fresh.revision
      end
    end

    # There is no way to hand OCCT the solids one by one and keep the loose face.
    test "cannot be cut in a shape that also has loose faces" do
      loose = Smith.polygon([{0, 0, 30}, {5, 0, 30}, {0, 5, 30}])
      touching = Smith.compound([@cube, Smith.translate(@cube, {10, 0, 0}), loose])
      apart = Smith.compound([@cube, Smith.translate(@cube, {12, 0, 0}), loose])

      assert {:error, %Error{step: 2, operation: :cut, reason: :wrong_shape_type}} =
               touching |> Smith.cut(@bar) |> Smith.evaluate()

      assert_volume(Smith.cut(apart, @bar), 1920)
      plain = Smith.compound([@cube, Smith.translate(@cube, {12, 0, 0})])
      assert_in_delta area(Smith.cut(apart, @bar)) - area(Smith.cut(plain, @bar)), 12.5, 1.0e-6
    end
  end

  describe "solids that are clear of each other" do
    test "go to OCCT as they are, with no comparison between them" do
      calls = count_calls(:common, 2)
      pair = Smith.compound([@cube, Smith.translate(@cube, {12, 0, 0})])
      native = shape(pair)

      for {operation, name} <- [{&Smith.cut/2, :cut}, {&Smith.fuse/2, :fuse}] do
        assert {:ok, result} = pair |> operation.(@plate) |> Smith.evaluate()
        assert {:ok, expected} = apply(OCEx, name, [native, shape(@plate)])
        assert {:ok, cleaned} = OCEx.clean(expected)
        assert {:ok, brep} = OCEx.to_brep(cleaned)
        assert result.revision == Smith.Geometry.hash(brep)
      end

      assert calls.() == 0
    end

    test "are allowed where their bounds meet" do
      cavity = Smith.cut(@cube, Smith.box(6, 6, 6, at: {2, 2, 2}))
      rattle = Smith.compound([cavity, Smith.box(2, 2, 2, at: {4, 4, 4})])

      assert_volume(Smith.cut(rattle, @bar), 784 + 8 - 2 * 2 * 4 - 8)
      assert_volume(Smith.common(rattle, @bar), 2 * 2 * 4 + 8)
      assert_volume(Smith.fuse(rattle, @plate), 784 + 8 + 600)

      line = Smith.line({-1, 5, 5}, {11, 5, 5})
      assert_in_delta length_of(Smith.common(rattle, line)), 6, 1.0e-6

      # An edge in the wall and a face in the block.
      sheet = Smith.section(Smith.box(1, 1, 20, at: {4.5, 4.5, 0}), Plane.xy(z: 5))
      tool = Smith.compound([Smith.line({0.5, 5, 5}, {1.5, 5, 5}), sheet])
      assert_in_delta area(Smith.common(rattle, tool)), 1, 1.0e-6
      assert_in_delta length_of(Smith.common(rattle, tool)), 1 + 4, 1.0e-6

      # One piece is not a collection.
      low = Plane.xy(z: 1)
      assert {:ok, :face} = rattle |> Smith.section(low) |> shape() |> OCEx.shape_type()
      below = Smith.split(rattle, low, keep: :negative)
      assert {:ok, :solid} = below |> shape() |> OCEx.shape_type()

      # The halves of each solid still share the face between them.
      halves = &(&1 |> Smith.split(Plane.xy(z: 5), keep: :both) |> shape() |> OCEx.faces())
      assert {:ok, whole} = halves.(rattle)
      assert {:ok, outer} = halves.(cavity)
      assert {:ok, inner} = halves.(@cube)
      assert length(whole) == length(outer) + length(inner)

      # Loose geometry changes nothing, since the solids have a gap between them.
      assert_volume(Smith.cut(Smith.compound([rattle, square(50)]), @bar), 784 + 8 - 24)
    end
  end

  describe "inspection" do
    test "counts material once however many solids hold it" do
      united = Smith.fuse(@cube, @shifted)
      {core, _} = @touching[:core_in_cavity]

      for {pair, whole, name} <- [
            {@overlapping, united, "overlapping"},
            {Smith.compound(core), @cube, "touching"}
          ] do
        assert {:ok, same} = Inspection.compare(pair, whole)
        assert_in_delta same.added_mm3, 0, 1.0e-6, name
        assert_in_delta same.removed_mm3, 0, 1.0e-6, name

        assert {:ok, drilled} = Inspection.compare(pair, Smith.cut(whole, @bar))
        assert_in_delta drilled.added_mm3, 0, 1.0e-6, name
        assert_in_delta drilled.removed_mm3, volume(Smith.common(whole, @bar)), 1.0e-6, name

        # A bar runs out of either pair, and a cube inside it does not.
        inner = Smith.box(1, 1, 1, at: {4, 4, 4})
        models = %{pair: pair, bar: @bar, inner: inner, block: @block}

        assert {:ok, report} =
                 Inspection.run(models,
                   checks: [
                     {:contained, :bar, :pair, [tolerance: 1.0e-6]},
                     {:contained, :inner, :pair, [tolerance: 1.0e-6]},
                     {:contained, :pair, :block, [tolerance: 1.0e-6]},
                     {:contained, :pair, :bar, [tolerance: 1.0e-6]}
                   ]
                 )

        assert [outside, inside, housed, stuck] = report.checks
        assert_in_delta outside.measured, 160 - volume(Smith.common(whole, @bar)), 1.0e-6, name
        assert inside.status == :passed, name
        assert housed.status == :passed, name
        assert_in_delta stuck.measured, volume(Smith.cut(whole, @bar)), 1.0e-6, name
      end
    end

    test "sees an obstacle or a protected part made of overlapping solids" do
      pin = Smith.box(2, 2, 2, at: {8, 4, 20})

      assert {:ok, removal} =
               Support.removal(pin, against: @overlapping, direction: {0, 0, -1})

      assert removal.status == :failed
      assert_in_delta removal.interference_mm3, 40, 1.0e-6

      # Two bars that cross at the middle of the pocket.
      keep =
        Smith.compound([
          Smith.box(40, 2, 2, at: {-10, 9, 6}),
          Smith.box(2, 40, 2, at: {9, -10, 6})
        ])

      stock = Smith.box(20, 20, 10)
      tool = Smith.box(6, 6, 6, at: {7, 7, 4})

      assert {:error, %Error{step: 2, operation: :pocket, reason: :protected_interference}} =
               stock |> Smith.pocket(tool, protected: %{wires: keep}) |> Smith.evaluate()

      assert {:ok, report} = Inspection.pocket(stock, tool, protected: %{wires: keep})
      assert_in_delta report.protected["wires"], 2 * (6 * 2 * 2) - 8, 1.0e-6
    end

    test "measures the walls that a feature leaves" do
      # Two plates that touch stay 1 mm thick each. A step that is a part of the
      # overlapping pair, from 10 to 12 mm, leaves 10 mm and 6 mm. The pair has no effect
      # on plates somewhere else.
      plates = for z <- [0, 1], do: Smith.box(20, 20, 1, at: {0, 0, z})
      far = for plate <- plates, do: Smith.translate(plate, {0, 0, 50})
      raised = Smith.compound(plates ++ [Smith.box(4, 4, 3, at: {8, 8, 2})])

      for {target, before, current, expected} <- [
            {raised, Smith.compound(plates), raised, 1},
            {@overlapping, @cube, Smith.box(12, 10, 10), 6},
            {Smith.compound([@overlapping | far]), @cube, Smith.box(12, 10, 10), 1}
          ] do
        assert {:ok, final} = Smith.evaluate(target)

        assert {:ok, %{checks: [check]}} =
                 Inspection.run(%{target: final},
                   features: %{target: %{step: {:added, before, current, final.revision}}},
                   checks: [
                     {:wall_thickness, :target, except: [:step], minimum: 0.1, tolerance: 0.1}
                   ]
                 )

        assert_in_delta check.measured, expected, 1.0e-6
      end
    end

    test "ignores loose geometry when it measures material" do
      loose = Smith.compound([@overlapping, Smith.line({30, 0, 0}, {31, 0, 0})])
      assert {:ok, same} = Inspection.compare(loose, Smith.fuse(@cube, @shifted))
      assert_in_delta same.added_mm3, 0, 1.0e-6
      assert_in_delta same.removed_mm3, 0, 1.0e-6

      # The edge runs through the obstacle, but only the box shares material with it.
      body = Smith.compound([Smith.box(2, 2, 2), Smith.line({5, 1, 1}, {9, 1, 1})])
      obstacle = Smith.box(20, 2, 2, at: {1, 0, 0})
      assert {:ok, gap} = Inspection.clearance(body, against: obstacle)
      assert_in_delta gap.interference_mm3, 4, 1.0e-6
      assert {{1.0, _, _}, {2.0, _, _}} = gap.bounds
    end

    test "still accepts overlapping members in clearances" do
      # A loose edge only adds to what a distance can be measured to.
      for body <- [
            @overlapping,
            Smith.compound([@overlapping, Smith.line({30, 0, 0}, {31, 0, 0})])
          ] do
        assert {:ok, gap} = Inspection.clearance(body, against: @bar)
        assert_in_delta gap.interference_mm3, 72, 1.0e-6
      end
    end
  end

  defp square(x),
    do: Smith.polygon([{x, 0, 0}, {x + 10, 0, 0}, {x + 10, 10, 0}, {x, 10, 0}])

  # How often Smith calls a native function from here on.
  defp count_calls(name, arity) do
    Code.ensure_loaded!(OCEx)
    session = :trace.session_create(__MODULE__, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)
    assert :trace.function(session, {OCEx, name, arity}, true, [:call_count]) == 1

    fn ->
      {:call_count, count} = :trace.info(session, {OCEx, name, arity}, :call_count)
      count
    end
  end

  defp shape(recipe) do
    assert {:ok, result} = Smith.evaluate(recipe)
    result.shape
  end

  defp reason(recipe) do
    with {:error, %Error{reason: reason}} <- Smith.evaluate(recipe), do: reason
  end

  defp volume(recipe) do
    assert {:ok, volume} = recipe |> shape() |> OCEx.volume()
    volume
  end

  defp area(recipe) do
    assert {:ok, area} = recipe |> shape() |> OCEx.area()
    area
  end

  defp length_of(recipe) do
    assert {:ok, edges} = recipe |> shape() |> OCEx.edges()

    for edge <- edges, reduce: 0 do
      sum ->
        assert {:ok, length} = OCEx.length(edge)
        sum + length
    end
  end

  defp assert_volume(recipe, expected, name \\ "") do
    actual = shape(recipe)
    assert {:ok, true} = OCEx.valid?(actual)
    assert {:ok, volume} = OCEx.volume(actual)
    assert_in_delta volume, expected, 1.0e-6, "#{name}: #{volume} instead of #{expected}"
  end
end
