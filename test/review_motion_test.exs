defmodule Smith.ReviewMotionTest do
  use ExUnit.Case, async: true
  alias Smith.{Assembly, Geometry, Inspection}
  alias Smith.Review.{Motion, Scene}

  defp slide(range) do
    Assembly.new(:slide)
    |> Assembly.part(:base, Smith.box(1, 1, 1))
    |> Assembly.part(:arm, Smith.box(1, 2, 3))
    |> Assembly.reference(:hidden_probe, Smith.box(2, 3, 4))
    |> Assembly.joint(:rail, on: :base)
    |> Assembly.joint(:lid_travel, on: :arm)
    |> Assembly.joint(:socket, on: :arm)
    |> Assembly.joint(:tip, on: :hidden_probe)
    |> Assembly.connect(:tip, to: :socket)
    |> Assembly.connect(:lid_travel, to: :rail, kind: :linear, offset: 4, limits: [offset: range])
  end

  defp build(recipe, controls) do
    assert {:ok, result} = Smith.evaluate(recipe)
    assert {:ok, scene} = Scene.build(result, [])
    Motion.build(result, controls, scene.items)
  end

  test "slider order, units, limits and initial coordinates survive serialization" do
    fixture =
      slide({0, 210})
      |> Assembly.part(:pivot, Smith.box(2, 1, 3))
      |> Assembly.joint(:turn, on: :pivot)
      |> Assembly.connect(:turn,
        to: :socket,
        kind: :revolute,
        angle: -11,
        limits: [angle: {-90, 90}]
      )

    controls = [:turn, {:lid_travel, [label: "Open lid", range: {2, 40}, step: 0.5]}]
    assert {:ok, motion} = build(fixture, controls)
    json = Geometry.json(motion) |> JSON.encode!()
    refute json =~ "hidden-probe"
    [turn, lid] = JSON.decode!(json)["controls"]
    assert turn["unit"] == "°" and turn["value"] == -11
    assert turn["min"] == -90 and turn["max"] == 90
    assert lid["id"] == "lid-travel" and lid["label"] == "Open lid"
    assert lid["min"] == 2 and lid["max"] == 40 and lid["step"] == 0.5
    assert lid["unit"] == "mm" and lid["value"] == 4
  end

  test "each unbounded coordinate needs a finite range, including nested multi-axis joints" do
    head =
      Assembly.new(:head)
      |> Assembly.part(:arm, Smith.box(1, 2, 3))
      |> Assembly.part(:tip, Smith.box(1, 1, 1))
      |> Assembly.joint(:socket, on: :arm)
      |> Assembly.joint(:ball_pin, on: :tip)
      |> Assembly.connect(:ball_pin,
        to: :socket,
        kind: :ball,
        angles: {-4, 2, 15},
        limits: [x: {-5, 5}]
      )

    fixture = Assembly.new(:fixture) |> Assembly.subassembly(:tool_head, head)
    assert {:error, :missing_joint_range} = build(fixture, ["tool_head/ball-pin"])
    controls = [{[:tool_head, :ball_pin], [range: [y: {-10, 10}, z: {-30, 30}]]}]
    assert {:ok, %{controls: sliders}} = build(fixture, controls)

    assert Enum.map(sliders, &{&1.id, &1.value, &1.max}) == [
             {"tool-head/ball-pin.x", -4, 5},
             {"tool-head/ball-pin.y", 2, 10},
             {"tool-head/ball-pin.z", 15, 30}
           ]
  end

  test "normalized aliases cannot select the same joint twice or resolve a shadowed source" do
    fixture =
      Assembly.new(:fixture)
      |> Assembly.part(:ground, Smith.box(1, 1, 1))
      |> Assembly.joint(:pivot, on: :ground)
      |> Assembly.subassembly(:left, slide({0, 10}))
      |> Assembly.subassembly(:right, slide({0, 10}))
      |> Assembly.connect("left/lid_travel", to: :pivot)

    assert {:ok, fixture} = Smith.evaluate(fixture)
    assert {:ok, scene} = Scene.build(fixture, [])

    for {controls, reason} <- [
          {["left/lid-travel"], :ambiguous_joint},
          {["right/rail"], :unconnected_joint},
          {["right/tip"], :unsupported_joint_motion},
          {[:absent], :unknown_joint},
          {["right/lid-travel", [:right, :lid_travel]], :duplicate_control}
        ] do
      assert {:error, ^reason} = Motion.build(fixture, controls, scene.items)
    end

    assert {:ok, %{controls: [right]}} = Motion.build(fixture, ["right/lid_travel"], scene.items)
    assert right.joint == "right/lid-travel"
  end

  test "rejects malformed inputs, unavailable initial poses and over-wide ranges" do
    assert {:ok, slide} = Smith.evaluate(slide({0, 10}))
    assert {:ok, scene} = Scene.build(slide, [])

    for range <- [{-1, 10}, {0, 11}, {5, 10}, {0, 3}] do
      assert {:error, :joint_limit} =
               Motion.build(slide, [lid_travel: [range: range]], scene.items)
    end

    for opts <- [
          [label: <<255>>],
          [label: "   "],
          [step: 0],
          [step: 1, step: 2],
          [step: Integer.pow(10, 400)],
          [range: {7, 1}],
          [range: {4, 4}],
          [range: {0, nil}],
          [range: [angle: {-1, 1}]],
          [angle: 90]
        ] do
      assert {:error, :invalid_control} = Motion.build(slide, [lid_travel: opts], scene.items)
    end

    assert {:error, :invalid_options} = Motion.build(slide, [:lid_travel | :bad], scene.items)
  end

  test "joint frames and coordinates must still match the evaluated snapshot" do
    assert {:ok, result} = Smith.evaluate(slide({0, 10}))
    assert {:ok, scene} = Scene.build(result, [])
    [tip, slide] = result.connections
    changed = put_in(slide.values.offset, 7)

    for stale <- [%{result | joints: []}, %{result | connections: [tip, changed]}] do
      assert {:error, :revision_mismatch} = Assembly.view(stale)
      assert {:error, :revision_mismatch} = Motion.build(stale, [:lid_travel], scene.items)

      assert {:error, :revision_mismatch} =
               Inspection.travel(stale,
                 joint: :lid_travel,
                 offset: {4, 5},
                 against: [:base],
                 tolerance: 0,
                 resolution: 1
               )
    end
  end

  test "a replaced subassembly cannot silently change its joint configuration" do
    parent = Assembly.new(:parent) |> Assembly.subassembly(:left, slide({0, 10}))
    assert {:ok, result} = Smith.evaluate(parent)
    assert {:ok, scene} = Scene.build(result, [])
    [entry] = result.entries
    assert {:ok, other} = Smith.evaluate(slide({0, 20}))
    assert other.revision == entry.result.revision

    for child <- [other, %{entry.result | joints: []}] do
      stale = %{result | entries: [%{entry | result: child}]}
      assert {:error, :revision_mismatch} = Assembly.view(stale)
      assert {:error, :revision_mismatch} = Motion.build(stale, ["left/lid-travel"], scene.items)
    end
  end

  test "a control needs an exported member somewhere in its driven subtree" do
    fixture =
      Assembly.new(:fixture)
      |> Assembly.part(:base, Smith.box(1, 1, 1))
      |> Assembly.reference(:probe, Smith.box(1, 2, 3))
      |> Assembly.joint(:rail, on: :base)
      |> Assembly.joint(:probe_slide, on: :probe)
      |> Assembly.connect(:probe_slide, to: :rail, kind: :linear, limits: [offset: {0, 10}])

    assert {:ok, result} = Smith.evaluate(fixture)
    assert {:ok, scene} = Scene.build(result, [])
    assert {:error, :invalid_control} = Motion.build(result, [:probe_slide], scene.items)
    assert {:ok, visible} = Scene.build(result, references: true)
    assert {:ok, %{controls: [probe]}} = Motion.build(result, [:probe_slide], visible.items)
    assert probe.id == "probe-slide"

    driven =
      fixture
      |> Assembly.part(:arm, Smith.box(1, 2, 2))
      |> Assembly.joint(:extension, on: :arm)
      |> Assembly.connect(:extension, to: :probe_slide, kind: :linear, limits: [offset: {0, 5}])

    assert {:ok, %{controls: controls}} = build(driven, [:probe_slide, :extension])
    assert Enum.map(controls, & &1.id) == ["probe-slide", "extension"]
  end

  test "travel identifies constraint changes even when the installed geometry is identical" do
    reports =
      for limit <- [10, 20, 10] do
        assert {:ok, result} = Smith.evaluate(slide({0, limit}))

        assert {:ok, travel} =
                 Inspection.travel(result,
                   joint: :lid_travel,
                   offset: {3, 5},
                   against: [:base],
                   method: :sampled,
                   tolerance: 1.0e-6,
                   resolution: 1
                 )

        assert travel.joint.initial == 4
        {result.revision, travel.joint.configuration}
      end

    assert [{revision, a}, {revision, b}, {revision, a}] = reports
    refute a == b
  end
end
