defmodule Smith.JointFixture do
  @moduledoc false
  # Every kind of joint, nested under tilted frames and solved from either end.
  import ExUnit.Assertions
  alias Smith.{Assembly, Plane}

  def solve(anchor, tilt, pose, lift_range \\ {-10, 10}) do
    box = Smith.box(2, 3, 5, at: {1, -2, 0})
    pickup = if anchor == :knuckle, do: :plate, else: :knuckle

    stage =
      Assembly.new(:stage)
      |> Assembly.part(:plate, box)
      |> Assembly.part(:runner, box)
      |> Assembly.part(:knuckle, box)
      |> Assembly.part(:spare, box, position: {4, 2, -6}, installed: false)
      |> Assembly.joint(:bearing, on: :plate, at: Plane.yz(origin: {1, 3, -1}))
      |> Assembly.joint(:lead_screw, on: :runner, at: Plane.xy(z: 3))
      |> Assembly.joint(:socket, on: :runner, at: Plane.xz(origin: {-3, 2, 1}))
      |> Assembly.joint(:wrist, on: :knuckle, at: Plane.yz(x: 1))
      |> Assembly.joint(:mount, on: anchor, at: Plane.xy(origin: {7, 1, 4}))
      |> Assembly.joint(:pickup, on: pickup, at: Plane.xz(y: 2))
      |> Assembly.connect(:wrist,
        to: :socket,
        kind: :ball,
        angles: pose.angles,
        limits: [x: {-90, 90}, y: {-90, 90}, z: {-90, 90}]
      )
      |> Assembly.connect(:lead_screw,
        to: :bearing,
        kind: :cylindrical,
        offset: pose.lift,
        angle: pose.turn,
        limits: [offset: lift_range, angle: {-180, 180}]
      )

    fixture =
      Assembly.new(:fixture)
      |> Assembly.part(:ground, box, position: {7, 11, 13}, rotation: {{1, 2, 3}, tilt})
      |> Assembly.subassembly(:stage, stage, rotation: {{1, 1, 0}, 37})
      |> Assembly.part(:follower, box)
      |> Assembly.reference(:tool, box)
      |> Assembly.joint(:fixed, on: :ground, at: Plane.new(normal: {2, 3, -1}))
      |> Assembly.joint(:constructor, on: :follower, at: :yz)
      |> Assembly.joint(:tip, on: :follower, at: Plane.xy(z: 7))
      |> Assembly.joint(:pin, on: :tool)
      |> Assembly.connect(:pin, to: :tip)
      |> Assembly.connect(:constructor,
        to: "stage/pickup",
        kind: :linear,
        offset: pose.slide,
        limits: [offset: {-8, 8}]
      )
      |> Assembly.connect("stage/mount",
        to: :fixed,
        kind: :revolute,
        angle: pose.mount,
        limits: [angle: {-120, 120}]
      )

    assert {:ok, result} = Smith.evaluate(fixture)
    result
  end

  def values(%{angles: {x, y, z}} = pose) do
    %{
      "constructor" => pose.slide,
      "stage/mount" => pose.mount,
      "stage/lead-screw.angle" => pose.turn,
      "stage/lead-screw.offset" => pose.lift,
      "stage/wrist.x" => x,
      "stage/wrist.y" => y,
      "stage/wrist.z" => z
    }
  end
end
