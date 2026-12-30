defmodule Smith.JointTravelTest do
  use ExUnit.Case, async: true
  alias Smith.{Assembly, Inspection, Plane}

  defp travel(source, opts) do
    Inspection.travel(source, opts ++ [method: :sampled, tolerance: 1.0e-6, resolution: 1])
  end

  defp slide do
    Assembly.new(:slide)
    |> Assembly.part(:base, Smith.box(1, 1, 1))
    |> Assembly.part(:arm, Smith.box(1, 1, 1))
    |> Assembly.joint(:rail, on: :base)
    |> Assembly.joint(:slide_pin, on: :arm)
    |> Assembly.joint(:mount, on: :arm)
    |> Assembly.joint(:tab, on: :base, at: Plane.xy(origin: {3, 0, 0}))
    |> Assembly.connect(:slide_pin, to: :rail, kind: :linear, offset: 4)
  end

  test "grounding the arm through an ancestor reverses travel and carries the base's follower" do
    fixture =
      Assembly.new(:fixture)
      |> Assembly.part(:ground, Smith.box(1, 1, 1, at: {10, 0, 0}))
      |> Assembly.subassembly(:slide, slide())
      |> Assembly.part(:follower, Smith.box(1, 1, 1))
      |> Assembly.part(:stop, Smith.box(1, 1, 1), position: {3, 0, -7})
      |> Assembly.joint(:socket, on: :ground)
      |> Assembly.joint(:pickup, on: :follower)
      |> Assembly.connect(:pickup, to: "slide/tab")
      |> Assembly.connect([:slide, :mount], to: :socket)

    assert {:ok, t} =
             travel(fixture, joint: [:slide, :slide_pin], offset: {4, 8}, against: [:stop])

    assert t.joint.path == "slide/slide-pin"
    assert Enum.sort(Map.keys(t.joint.moving)) == ["follower", "slide/base"]
    assert t.status == :failed
    assert_in_delta t.first_contact.at, 2, 1.0e-6
    assert {:ok, pose} = Inspection.travel_pose(t, at: 3, against: :stop)
    assert {:ok, volume} = OCEx.volume(pose.intersection.shape)
    assert_in_delta volume, 1, 1.0e-7
  end

  defp carriage do
    disabled =
      Assembly.new(:spares)
      |> Assembly.part(:body, Smith.box(1, 1, 1))
      |> Assembly.reference(:probe, Smith.box(1, 1, 1), position: {4, 0, 3})

    runner =
      Assembly.new(:runner)
      |> Assembly.part(:shoe, Smith.box(1, 1, 1))
      |> Assembly.part(:lid, Smith.box(1, 1, 1), position: {2, 0, 0})
      |> Assembly.reference(:board, Smith.box(1, 1, 1), position: {4, 0, 0})
      |> Assembly.part(:coupon, Smith.box(1, 1, 1), position: {4, 0, 3}, installed: false)
      |> Assembly.subassembly(:spares, disabled, installed: false)
      |> Assembly.joint(:pin, on: :shoe)

    rack =
      Assembly.new(:rack)
      |> Assembly.part(:post, Smith.box(1, 1, 1, at: {10, 0, 0}))
      |> Assembly.reference(:limit_switch, Smith.box(1, 1, 1), position: {4, 0, 3})
      |> Assembly.joint(:rail, on: :post)

    Assembly.new(:carriage)
    |> Assembly.subassembly(:runner, runner)
    |> Assembly.subassembly(:rack, rack)
    |> Assembly.connect("runner/pin", to: "rack/rail", kind: :linear)
  end

  test "whole-instance motion includes nested references but not extras or disabled branches" do
    assert {:ok, result} = Smith.evaluate(carriage())
    assert {:ok, board} = Assembly.fetch(result, "runner/board")
    assert {:ok, switch} = Assembly.fetch(result, "rack/limit-switch")

    for against <- [[:rack], [[:rack, :limit_switch]]] do
      assert {:ok, t} = travel(result, joint: "runner/pin", offset: {0, 4}, against: against)
      assert t.status == :failed
      assert_in_delta t.first_contact.at, 2, 1.0e-6
      assert t.joint.obstacles["rack/limit-switch"] == switch.revision
      assert t.joint.moving["runner/board"] == board.revision
      assert Enum.sort(Map.keys(t.joint.moving)) == ["runner/board", "runner/lid", "runner/shoe"]
    end
  end

  test "unrepresentable joint coordinates and malformed replay paths give tagged errors" do
    assert {:ok, result} = Smith.evaluate(carriage())
    slide = [joint: "runner/pin", against: ["rack/limit_switch"]]

    assert {:error, %Smith.Error{operation: :travel, option: {:invalid, :offset}}} =
             travel(result, [offset: {0.0, Integer.pow(10, 350)}] ++ slide)

    assert {:ok, t} = travel(result, [offset: {0, 4}] ++ slide)
    assert {:ok, p} = Inspection.travel_pose(t, at: 0, against: [:rack, :limit_switch])
    assert p.against == "rack/limit-switch"
    assert {:error, :invalid_name} = Inspection.travel_pose(t, at: 0, against: [:rack | :bad])
    assert {:error, :invalid_name} = Inspection.interference(t, at: 0, against: [:rack | :bad])
  end

  test "obstacle paths must name disjoint, stationary, enabled geometry" do
    assert {:ok, result} = Smith.evaluate(carriage())

    for {against, reason} <- [
          {[:runner], :moving_obstacle},
          {["runner/board"], :moving_obstacle},
          {["runner/coupon"], :uninstalled_part},
          {["runner/spares/probe"], :uninstalled_part},
          {[:missing], :unknown_part},
          {[:rack, :limit_switch], :unknown_part},
          {["rack/limit-switch", [:rack, :limit_switch]], :duplicate_part},
          {["rack/post", :rack], :overlapping_obstacles}
        ] do
      assert {:error, ^reason} =
               travel(result, joint: "runner/pin", offset: {0, 1}, against: against)
    end

    for against <- [[:rack | :invalid], [[:rack | :invalid]], []] do
      assert {:error, %Smith.Error{operation: :travel, option: {:invalid, :against}}} =
               travel(result, joint: "runner/pin", offset: {0, 1}, against: against)
    end
  end

  test "nested joint selectors distinguish instances, inactive joints and duplicate sources" do
    fixture =
      Assembly.new(:fixture)
      |> Assembly.part(:ground, Smith.box(1, 1, 1))
      |> Assembly.joint(:socket, on: :ground)
      |> Assembly.subassembly(:left, slide())
      |> Assembly.subassembly(:right, slide(), position: {10, 0, 0})
      |> Assembly.subassembly(:disabled, slide(), installed: false)
      |> Assembly.connect("left/slide_pin", to: :socket)

    assert {:ok, result} = Smith.evaluate(fixture)

    for {joint, reason} <- [
          {"left/slide-pin", :ambiguous_joint},
          {[:right, :rail], :unconnected_joint},
          {"right/absent", :unknown_joint},
          {"disabled/slide-pin", :uninstalled_part}
        ] do
      assert {:error, ^reason} = travel(result, joint: joint, offset: {4, 5}, against: [:ground])
    end

    opts = [joint: "right/slide_pin", offset: {4, 5}]
    assert {:error, :moving_obstacle} = travel(result, [against: [:right]] ++ opts)
    assert {:ok, t} = travel(result, [against: ["right/base"]] ++ opts)
    assert Map.keys(t.joint.moving) == ["right/arm"]
  end

  defp mechanism(kind, opts \\ []) do
    Assembly.new(:fixture)
    |> Assembly.part(:post, Smith.box(1, 1, 1), position: {10, 20, 30})
    |> Assembly.part(:arm, Smith.box(1, 1, 1, at: {2, 0, 0}))
    |> Assembly.joint(:axis, on: :post)
    |> Assembly.joint(:pin, on: :arm)
    |> Assembly.connect(:pin, [to: :axis, kind: kind] ++ opts)
  end

  test "absolute cylindrical ranges freeze the other evaluated coordinate and honor limits" do
    recipe =
      mechanism(:cylindrical, angle: 90, offset: 5, limits: [angle: {-90, 90}, offset: {3, 7}])

    assert {:ok, result} = Smith.evaluate(recipe)
    opts = [joint: :pin, against: [:post], method: :sampled, tolerance: 1.0e-6, resolution: 45]

    for {key, range, start, finish} <- [
          {:angle, {0, -90}, {12, 20, 35}, {10, 17, 35}},
          {:offset, {7, 3}, {9, 22, 37}, {9, 22, 33}}
        ] do
      assert {:ok, t} = Inspection.travel(result, [{key, range} | opts])
      assert t.joint.coordinate == key
      assert t.joint.range == range
      assert t.requested_travel == elem(range, 0) - elem(range, 1)

      for {at, expected} <- [{0, start}, {t.requested_travel, finish}] do
        assert {:ok, pose} = Inspection.travel_pose(t, at: at, against: :post)
        assert {:ok, {low, _}} = OCEx.bounds(pose.moving.shape)

        for {actual, want} <- Enum.zip(Tuple.to_list(low), Tuple.to_list(expected)),
            do: assert_in_delta(actual, want, 1.0e-7)
      end
    end

    for invalid <- [[angle: {91, 0}], [angle: {0, -91}], [offset: {2, 5}], [offset: {6, 8}]] do
      assert {:error, :joint_limit} = Inspection.travel(result, invalid ++ opts)
    end

    for invalid <- [[], [angle: {0, 0}], [offset: {3, :end}], [angle: {0, 90}, offset: {4, 5}]] do
      assert {:error, %Smith.Error{reason: :invalid_options}} =
               Inspection.travel(result, invalid ++ opts)
    end
  end

  test "a scalar range cannot drive rigid, ball, or wrong-coordinate connections" do
    for {kind, key} <- [rigid: :angle, ball: :angle, revolute: :offset, linear: :angle] do
      assert {:error, :unsupported_joint_motion} =
               travel(mechanism(kind), [{key, {0, 1}}, joint: :pin, against: [:post]])
    end
  end
end
