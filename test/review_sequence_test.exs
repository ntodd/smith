defmodule Smith.ReviewSequenceTest do
  use ExUnit.Case, async: true
  alias Smith.{Assembly, Inspection, Motion, Plane, Review}

  Code.require_file("support/review_file.exs", __DIR__)

  @moduletag :tmp_dir

  defp gate(lift \\ 0, drive \\ []) do
    Assembly.new(:gate)
    |> Assembly.part(:base, Smith.box(40, 10, 1))
    |> Assembly.part(:cart, Smith.box(6, 6, 4, at: {1, 2, 1.5}))
    |> Assembly.part(:bar, Smith.box(2, 10, 6, at: {20, 0, 1.5}))
    |> Assembly.reference(:post, Smith.box(2, 2, 2, at: {36, 4, 2}))
    |> Assembly.joint(:rail, on: :base, at: Plane.yz())
    |> Assembly.joint(:floor, on: :base)
    |> Assembly.joint(:drive, on: :cart, at: Plane.yz())
    |> Assembly.joint(:lift, on: :bar)
    |> Assembly.connect(:drive, [to: :rail, kind: :linear] ++ drive)
    |> Assembly.connect(:lift, to: :floor, kind: :cylindrical, offset: lift)
    |> Smith.Case.evaluate!()
  end

  defp passing do
    Motion.new()
    |> Motion.move([{"lift.offset", 6}], name: "Lift the bar")
    |> Motion.move([drive: 24], name: "Drive through")
  end

  defp check(source, motion, opts \\ []) do
    opts = Keyword.merge([minimum: 0.25, tolerance: 1.0e-6, resolution: 0.25], opts)
    assert {:ok, report} = Inspection.sequence(source, motion, opts)
    report
  end

  defp export(dir, source, opts) do
    path = Path.join(dir, "review.html")
    with {:ok, _} <- Review.export(source, [path: path] ++ opts), do: Smith.ReviewFile.read!(path)
  end

  test "a checked sequence brings its own controls, phases and events", %{tmp_dir: dir} do
    gate = gate()
    report = check(gate, passing())
    assert report.status == :passed
    assert %{"variants" => [design]} = export(dir, gate, sequence: report)

    # The angle has no limits and does not move, but the slider still needs a range.
    controls = Map.new(design["controls"], &{&1["id"], {&1["min"], &1["max"]}})
    assert controls == %{"drive" => {0, 24}, "lift.offset" => {0, 6}, "lift.angle" => {-1, 1}}

    assert %{"status" => "passed", "coverage" => "continuous"} = sequence = design["sequence"]
    assert [first, second] = sequence["phases"]
    assert %{"name" => "Lift the bar", "status" => "passed"} = first
    assert first["from"] == %{"drive" => 0, "lift.offset" => 0}
    assert first["to"] == %{"drive" => 0, "lift.offset" => 6}
    assert second["to"] == %{"drive" => 24, "lift.offset" => 6}

    assert [%{"kind" => "minimum_clearance", "highlight" => pair, "phase" => _, "progress" => _}] =
             sequence["events"]

    assert length(pair) == 2
  end

  test "problems are events at their pose, with hardware references shown", %{tmp_dir: dir} do
    gate = gate()
    report = check(gate, Motion.move(Motion.new(), [drive: 31], name: "Charge"))
    assert report.status == :failed
    %{"variants" => [design]} = export(dir, gate, sequence: report)
    assert "post" in Enum.map(design["items"], & &1["key"])

    assert [bar, post] =
             Enum.reject(design["sequence"]["events"], &(&1["kind"] == "minimum_clearance"))

    assert %{"kind" => "overlap", "status" => "failed", "phase" => 0} = bar
    assert bar["highlight"] == ["bar", "cart"]
    assert bar["name"] == "Bar and cart collide"
    # The bar starts 13 mm ahead of the cart and the post 29 mm.
    assert_in_delta 31 * bar["progress"], 13, 0.3
    assert post["name"] == "Cart and post collide"
    assert_in_delta 31 * post["progress"], 29, 0.3

    # Leaving the reference out is allowed, but it cannot be highlighted.
    %{"variants" => [design]} = export(dir, gate, sequence: report, references: false)
    assert "post" not in Enum.map(design["items"], & &1["key"])
    assert Enum.at(design["sequence"]["events"], 1)["highlight"] == ["cart"]
  end

  test "controls you configure are kept if the sequence fits them", %{tmp_dir: dir} do
    gate = gate()
    report = check(gate, passing())
    wide = [drive: [label: "Drive", range: {-5, 30}, step: 1]]
    %{"variants" => [design]} = export(dir, gate, sequence: report, controls: wide)

    assert [%{"id" => "drive", "label" => "Drive", "min" => -5, "max" => 30, "step" => 1} | rest] =
             design["controls"]

    assert length(rest) == 2

    narrow = [drive: [range: {0, 10}]]
    assert {:error, :joint_limit} = export(dir, gate, sequence: report, controls: narrow)
  end

  test "a sequence belongs to the design and pose it was checked on", %{tmp_dir: dir} do
    gate = gate()
    report = check(gate, passing())
    assert {:error, :revision_mismatch} = export(dir, gate(1), sequence: report)
    assert {:error, :revision_mismatch} = export(dir, Smith.box(1, 1, 1), sequence: report)

    assert {:error, %Smith.Error{reason: :invalid_options}} =
             export(dir, gate, sequence: passing())

    assert {:error, %Smith.Error{reason: :invalid_options}} =
             export(dir, gate, sequence: %{kind: :sequence})

    hasty = check(gate, Motion.move(Motion.new(), %{"lift.offset" => 6, "drive" => 24}))
    variants = [{"Together", {gate, sequence: hasty}}]
    %{"variants" => designs} = export(dir, gate, sequence: report, variants: variants)
    assert ["passed", "failed"] = Enum.map(designs, & &1["sequence"]["status"])
  end

  test "malformed reports and controls are tagged errors", %{tmp_dir: dir} do
    gate = gate()
    report = check(gate, passing())
    [phase | rest] = report.phases

    for broken <- [
          Map.delete(report, :coordinates),
          Map.delete(report, :analysis),
          Map.delete(report, :unchecked),
          %{report | phases: [Map.delete(phase, :from) | rest]},
          %{report | phases: [%{phase | to: Map.put(phase.to, "missing", 1)} | rest]},
          %{report | phases: [%{phase | to: %{"drive" => :far}} | rest]},
          %{report | phases: [phase | :tail]},
          %{report | phases: [:up]},
          %{report | phases: [%{phase | checks: [%{}]} | rest]},
          %{
            report
            | phases: [
                %{phase | checks: [%{hd(phase.checks) | status: :error, unresolved: [%{}]}]}
                | rest
              ]
          },
          %{report | coordinates: [%{joint: "none"}]},
          %{report | coordinates: [%{hd(report.coordinates) | id: "none"}]},
          %{report | minimum_clearance: %{}},
          %{report | minimum_clearance: %{report.minimum_clearance | progress: 1.6}},
          %{report | minimum_clearance: %{report.minimum_clearance | progress: "0.5"}},
          %{report | minimum_clearance: %{report.minimum_clearance | phase: 3}},
          %{report | minimum_clearance: %{report.minimum_clearance | models: [:bar, "cart"]}},
          %{report | minimum_clearance: %{report.minimum_clearance | models: ["", "cart"]}},
          %{report | minimum_clearance: %{report.minimum_clearance | models: [<<255>>, "cart"]}},
          %{report | unchecked: [%{reason: :ignored}]},
          %{report | unchecked: [%{reason: :ignored, models: ["a", "b"], phases: [1 | :bad]}]},
          %{report | unchecked: [%{reason: :ignored, models: ["a", "b"], phases: [3]}]},
          %{report | analysis: %{coverage: :continuous}},
          :report
        ] do
      assert {:error, reason} = export(dir, gate, sequence: broken)

      assert match?(%Smith.Error{operation: :review, option: {:invalid, :sequence}}, reason) or
               reason == :unknown_joint
    end

    # Another spelling of the same coordinate is not the one the poses use.
    spelled = fn pose ->
      Map.new(pose, fn {id, v} -> {String.replace(id, "drive", "drive.offset"), v} end)
    end

    respelled = %{
      report
      | coordinates:
          Enum.map(
            report.coordinates,
            &%{&1 | id: String.replace(&1.id, "drive", "drive.offset")}
          ),
        phases: Enum.map(report.phases, &%{&1 | from: spelled.(&1.from), to: spelled.(&1.to)})
    }

    assert {:error, %Smith.Error{reason: :invalid_options}} =
             export(dir, gate, sequence: respelled)

    # Labels in the coordinate list are not what the controls are built from.
    renamed = %{report | coordinates: Enum.map(report.coordinates, &%{&1 | joint: "missing"})}
    assert %{"variants" => [%{"controls" => [_ | _]}]} = export(dir, gate, sequence: renamed)

    for controls <- [[{}], [:drive | :bad], :drive, [{:drive, 1, 2}], [nil], [1]] do
      assert {:error, _} = export(dir, gate, sequence: report, controls: controls)
    end

    # The same installed parts on another joint need their own inspection.
    other = gate(0, limits: [offset: {0, 40}])
    assert other.revision == gate.revision
    forged = %{report | configuration: other.configuration}
    assert {:error, :revision_mismatch} = export(dir, other, sequence: report)
    assert {:error, :revision_mismatch} = export(dir, other, sequence: forged)
  end

  test "a pass does not hide what was left out, or that nothing was checked", %{tmp_dir: dir} do
    gate = gate()

    motion =
      Motion.new()
      |> Motion.move([drive: 24], ignore: [bar: :cart], name: "Force it")
      |> Motion.move([drive: 25], name: "Carry on")

    report = check(gate, motion)
    assert report.status == :passed
    %{"variants" => [design]} = export(dir, gate, sequence: report)
    assert design["sequence"]["ignored"] == ["bar and cart in phase 1"]

    all = check(gate, passing(), ignore: [bar: :cart])
    %{"variants" => [design]} = export(dir, gate, sequence: all)
    assert design["sequence"]["ignored"] == ["bar and cart"]

    still = check(gate, Motion.move(Motion.new(), drive: 0))
    %{"variants" => [design]} = export(dir, gate, sequence: still)
    assert %{"status" => "error", "coverage" => "none", "events" => []} = design["sequence"]
    assert [%{"status" => "unchecked"}] = design["sequence"]["phases"]
  end

  test "undecided pairs stay on the timeline and are not called collisions", %{tmp_dir: dir} do
    gate = gate()
    # The budget runs out before the second phase is measured at all.
    turn = &Motion.move(&1, [{"lift.angle", &2}])
    motion = Motion.new() |> turn.(10) |> turn.(0)
    report = check(gate, motion, minimum: 0.49, max_evaluations: 3, resolution: 0.01)
    assert %{status: :error, reason: :evaluation_limit} = report
    %{"variants" => [design]} = export(dir, gate, sequence: report)
    events = design["sequence"]["events"]
    assert Enum.all?(events, &(&1["kind"] == "undecided"))
    problems = for phase <- report.phases, c <- phase.checks, c.status == :error, do: phase.index
    assert Enum.map(events, &(&1["phase"] + 1)) == problems
    assert Enum.any?(events, &(&1["measured"] == nil))

    # An overlap within the volume tolerance is not a collision.
    graze = Motion.move(Motion.new(), drive: 13.001)
    report = check(gate, graze, minimum: 0, volume_tolerance: 0.05)
    assert %{status: :error, first_interference: nil} = report
    %{"variants" => [design]} = export(dir, gate, sequence: report)
    assert [%{"name" => "Bar and cart are undecided"}] = design["sequence"]["events"]
  end

  test "designs without a sequence say so", %{tmp_dir: dir} do
    assert %{"variants" => [%{"sequence" => nil}]} = export(dir, gate(), [])
  end
end
