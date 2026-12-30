defmodule Smith.ReviewPresetsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Smith.{Assembly, Material, Part, Plane, Review, ReviewFile}
  alias Smith.Review.{Motion, Presets, Scene}

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  if @runs < 1, do: raise("SMITH_PROPERTY_RUNS must be positive")

  setup_all do
    head =
      Assembly.new(:head)
      |> Assembly.part(:probe_tip, Smith.box(2, 3, 4),
        position: {3, -5, 2},
        rotation: {{0, 0, 1}, 90}
      )

    carriage =
      Assembly.new(:carriage)
      |> Assembly.part(:rail, Smith.box(5, 6, 2))
      |> Assembly.reference(:guide, Smith.box(1, 1, 1))
      |> Assembly.subassembly(:tool_head, head,
        position: {5, 1, 6},
        rotation: {{1, 0, 0}, 45}
      )
      |> Assembly.part(:shaft, Smith.box(2, 2, 3))
      |> Assembly.joint(:spindle, on: :rail)
      |> Assembly.joint(:shaft_turn, on: :shaft)
      |> Assembly.connect(:shaft_turn,
        to: :spindle,
        kind: :cylindrical,
        limits: [angle: {-90, 90}, offset: {0, 3}]
      )

    fixture =
      Assembly.new(:fixture)
      |> Assembly.part(:slide_table_stop, Smith.box(3, 2, 1))
      |> Assembly.subassembly(:slide_table, carriage)
      |> Assembly.joint(:socket, on: :slide_table_stop, at: Plane.yz(x: 9))
      |> Assembly.joint(:table_lift, on: :slide_table)
      |> Assembly.connect(:table_lift,
        to: :socket,
        kind: :linear,
        offset: 2,
        limits: [offset: {0, 10}]
      )

    assert {:ok, result} = Smith.evaluate(fixture)
    assert {:ok, scene} = Scene.build(result, [])
    controls = [:table_lift, "slide_table/shaft_turn"]
    assert {:ok, motion} = Motion.build(result, controls, scene.items)
    %{result: result, scene: Map.merge(scene, motion)}
  end

  defp build(ctx, opts), do: Presets.build(ctx.result, ctx.scene, opts)

  test "scenes retain order, exact partial poses, world clips and exported group membership",
       ctx do
    plane = Plane.new(origin: {2, 3, 5}, normal: {0, 3, 4})

    scenes = [
      [name: "Assembled", view: :isometric],
      [name: "Lifted", pose: [table_lift: 7.25]],
      [
        name: "Section",
        view: :top,
        layout: :display,
        clip: {plane, :negative},
        pose: [{"slide_table/shaft_turn.angle", -90}, {"slide-table/shaft-turn.offset", 3}],
        highlight: [:slide_table, [:slide_table, :tool_head], "slide_table/rail"]
      ]
    ]

    assert {:ok, %{scenes: [assembled, lifted, section]}} = build(ctx, scenes: scenes)
    assert assembled.name == "Assembled" and assembled.view == :isometric
    assert assembled.layout == :installed and assembled.clip == nil
    assert lifted.view == nil and lifted.pose == %{"table-lift" => 7.25}
    assert section.view == :top and section.layout == :display

    assert section.pose == %{
             "slide-table/shaft-turn.angle" => -90,
             "slide-table/shaft-turn.offset" => 3
           }

    assert section.clip.keep == :negative and section.clip.origin == [2, 3, 5]
    assert [x, y, z] = section.clip.normal
    assert_in_delta x, 0.0, 1.0e-12
    assert_in_delta y, 0.6, 1.0e-12
    assert_in_delta z, 0.8, 1.0e-12

    assert section.highlight == [
             "slide-table/rail",
             "slide-table/tool-head/probe-tip",
             "slide-table/shaft"
           ]
  end

  @tag :tmp_dir
  test "member points stay local while free points stay in world coordinates", ctx do
    path = Path.join(ctx.tmp_dir, "notes.html")
    text = "<probe> </script> & 0.5 mm"
    leaf = [on: [:slide_table, :tool_head, :probe_tip], at: {1, 2, 3}, text: text]
    world = [at: {0, 0, -1}, text: "Datum"]
    scenes = [[name: "Lift", layout: :exploded, pose: [table_lift: 10]]]

    assert {:ok, _} =
             Review.export(ctx.result,
               path: path,
               controls: [:table_lift],
               scenes: scenes,
               annotations: [leaf, world]
             )

    [variant] = ReviewFile.read!(path)["variants"]
    [preset] = variant["scenes"]
    assert preset["layout"] == "exploded" and preset["pose"] == %{"table-lift" => 10}
    [tip, datum] = variant["annotations"]
    assert tip["on"] == "slide-table/tool-head/probe-tip"
    assert tip["at"] == [1, 2, 3] and tip["text"] == text
    assert datum["on"] == nil and datum["at"] == [0, 0, -1] and datum["text"] == "Datum"
  end

  test "part region names are literal, not assembly paths" do
    material = Material.new(:shell, color: "#0055AA")

    part =
      Part.new(:plate)
      |> Part.region("front/blue_line", Smith.box(1, 1, 1), material: material)

    assert {:ok, result} = Smith.evaluate(part)
    assert {:ok, scene} = Scene.build(result, [])
    assert {:ok, motion} = Motion.build(result, [], scene.items)
    ctx = %{result: result, scene: Map.merge(scene, motion)}
    note = [on: "front/blue_line", at: {1, 0, 0}, text: "Tip"]
    assert {:ok, %{annotations: [anchor]}} = build(ctx, annotations: [note])
    assert anchor.on == "front/blue_line"
    assert {:error, :unknown_part} = build(ctx, annotations: [Keyword.put(note, :on, :front)])
  end

  property "an unambiguous subassembly anchor follows its leaf in the leaf's own frame", ctx do
    check all(
            x <- integer(-100..100),
            y <- integer(-100..100),
            z <- integer(-100..100),
            max_runs: @runs
          ) do
      # The tip is rotated 90 degrees about local Z, then translated by {3, -5, 2}.
      note = [on: "slide_table/tool_head", at: {3 - y, x - 5, z + 2}, text: "Tip"]
      assert {:ok, %{annotations: [anchor]}} = build(ctx, annotations: [note])
      assert anchor.on == "slide-table/tool-head/probe-tip"
      assert [a, b, c] = anchor.at
      assert_in_delta a, x, 1.0e-9
      assert_in_delta b, y, 1.0e-9
      assert_in_delta c, z, 1.0e-9
    end
  end

  test "ambiguous, omitted and missing components cannot become anchors", ctx do
    note = [on: :slide_table, at: {1, 2, 3}, text: "Which one?"]
    assert {:error, :ambiguous_selection} = build(ctx, annotations: [note])

    for path <- [:missing, "slide_table/guide", "slide_table/rail/child", "slide_table/"] do
      assert {:error, :unknown_part} = build(ctx, annotations: [Keyword.put(note, :on, path)])
      assert {:error, :unknown_part} = build(ctx, scenes: [[name: "Check", highlight: [path]]])
    end
  end

  test "poses must identify exported sliders exactly once and respect their limits", ctx do
    for {pose, reason} <- [
          {[missing: 1], :unknown_control},
          {[{"slide_table/shaft_turn", 0}], :unknown_control},
          {[{:table_lift, 2}, {"table-lift", 3}], :duplicate_control},
          {[table_lift: -0.01], :joint_limit},
          {[{"slide_table/shaft_turn.angle", 91}], :joint_limit},
          {[table_lift: "3"], :invalid_pose},
          {[:table_lift], :invalid_pose}
        ] do
      assert {:error, ^reason} = build(ctx, scenes: [[name: "Check", pose: pose]])
    end
  end

  test "rejects malformed or duplicate scene names, invalid options and degenerate planes", ctx do
    assert {:error, :duplicate_name} = build(ctx, scenes: [[name: "Top"], [name: " Top "]])

    for scene <- [
          [],
          [name: <<255>>],
          [name: " "],
          [name: "A", name: "B"],
          [name: "A", layout: :print],
          [name: "A", view: :perspective],
          [name: "A", highlight: :slide_table],
          [name: "A", unknown: 1]
        ] do
      assert {:error, :invalid_scene} = build(ctx, scenes: [scene])
    end

    for clip <- [{Plane.xy(), :both}, {Plane.new(normal: {0, 0, 0}), :positive}, :top] do
      assert {:error, :invalid_plane} = build(ctx, scenes: [[name: "Section", clip: clip]])
    end

    for opts <- [
          [scenes: :top],
          [annotations: %{}],
          [scenes: [], scenes: []],
          [views: []],
          [annotations: [[:text] | :bad]]
        ] do
      assert {:error, %Smith.Error{reason: :invalid_options}} = build(ctx, opts)
    end
  end

  test "annotation text and coordinates must be valid and safe for the browser", ctx do
    for point <- [{1, 2}, {1, 2, nil}, {1.0e300, 2, 3}, {Integer.pow(10, 400), 2, 3}] do
      assert {:error, :invalid_annotation} = build(ctx, annotations: [[at: point, text: "Pin"]])
    end

    for text <- [nil, <<255>>, "", "   "] do
      assert {:error, :invalid_annotation} =
               build(ctx, annotations: [[at: {1, 2, 3}, text: text]])
    end

    clip = {Plane.xz(y: 1.0e300), :positive}
    assert {:error, :invalid_plane} = build(ctx, scenes: [[name: "Section", clip: clip]])
  end
end
