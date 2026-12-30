defmodule Smith.CaseTest do
  # OCEx serializes kernel calls, so running this beside other geometry tests
  # only spends its timeouts, and theirs, waiting for each other.
  use Smith.Case, async: false
  alias Smith.{Assembly, Inspection, Measure, Motion, Plane}
  alias ExUnit.AssertionError

  # Opens the packaged payload, so a review is checked by content and not just by existence.
  Code.require_file("support/review_file.exs", __DIR__)

  defp pin(x), do: Smith.box(4, 4, 4, at: {x, 0, 0})
  defp block, do: Smith.box(20, 4, 4)

  defp slide(start \\ 10) do
    Assembly.new(:slide)
    |> Assembly.part(:base, Smith.box(80, 30, 4))
    |> Assembly.part(:carriage, Smith.box(20, 24, 8, at: {0, 3, 5}))
    |> Assembly.part(:stop, Smith.box(4, 30, 12, at: {68, 0, 4}))
    |> Assembly.joint(:track, on: :base, at: Plane.yz())
    |> Assembly.joint(:travel, on: :carriage, at: Plane.yz())
    |> Assembly.connect(:travel,
      to: :track,
      kind: :linear,
      limits: [offset: {0, 56}],
      offset: start
    )
  end

  # Column alignment is presentation; compare single-spaced text.
  defp message(fun),
    do: assert_raise(AssertionError, fun).message |> String.replace(~r/ {2,}/, " ")

  defp artifacts(dir), do: Path.wildcard(Path.join(dir, "**/*.*")) |> Enum.map(&Path.basename/1)

  defp review(dir) do
    [path] = Path.wildcard(Path.join(dir, "**/review.html"))
    Smith.ReviewFile.read!(path)
  end

  defp report(dir) do
    [path] = Path.wildcard(Path.join(dir, "**/report.json"))
    path |> File.read!() |> JSON.decode!()
  end

  test "passing requirements return their report and leave no artifacts", %{tmp_dir: dir} do
    sources = %{pin: pin(20.3), block: block()}
    report = assert_clearance(sources, :pin, :block, minimum: 0.25)
    assert %Inspection{status: :passed, checks: [%{measured: gap}]} = report
    assert_in_delta gap, 0.3, 1.0e-9

    travel =
      assert_travel(slide(), joint: :travel, offset: {0, 47}, against: :stop, resolution: 1)

    assert travel.analysis.coverage == :continuous
    assert artifacts(dir) == []
  end

  test "a small gap reports measured, required, shortfall and where", %{tmp_dir: dir} do
    message =
      message(fn ->
        assert_clearance(%{pin: pin(20.1), block: block()}, :pin, :block, minimum: 0.25)
      end)

    assert message =~ "Requirement failed: clearance of pin and block"
    assert message =~ "measured 0.1 mm"
    assert message =~ "required at least 0.25 mm"
    assert message =~ "short by 0.15 mm"
    assert message =~ "between (20.1, "
    assert message =~ "review.html"
    assert Enum.sort(artifacts(dir)) == ["report.json", "review.html"]
    assert [%{"status" => "failed", "measured" => measured}] = report(dir)["checks"]
    assert_in_delta measured, 0.1, 1.0e-9

    assert [scene] = review(dir)["variants"]
    assert Enum.map(scene["items"], & &1["key"]) |> Enum.sort() == ["block", "pin"]
    assert [%{"status" => "failed", "kind" => "run"}] = scene["inspections"]
  end

  test "zero clearance does not excuse overlap" do
    sources = %{pin: pin(19), block: block()}
    message = message(fn -> assert_clearance(sources, :pin, :block, minimum: 0) end)
    assert message =~ "overlap 16 mm³ (allowed 1.0e-7 mm³)"
    refute message =~ "short by"

    # Contact is a legitimate zero-clearance pass.
    assert_clearance(%{pin: pin(20), block: block()}, :pin, :block, minimum: 0)
  end

  test "assembly members are addressed by path and reviewed in place", %{tmp_dir: dir} do
    nested =
      Assembly.new(:bench)
      |> Assembly.subassembly(:stage, slide(47.9))
      |> Assembly.part(:wall, Smith.box(1, 1, 1, at: {200, 0, 0}))

    assert_clearance(nested, "stage/carriage", [:stage, :base], minimum: 0.9)

    message =
      message(fn -> assert_clearance(nested, "stage/carriage", "stage/stop", minimum: 0.25) end)

    assert message =~ "clearance of stage/carriage and stage/stop"
    assert message =~ "short by 0.15 mm"
    assert [scene] = review(dir)["variants"]
    assert "wall" in Enum.map(scene["items"], & &1["key"])

    assert message(fn -> assert_clearance(nested, "stage/carriage", :missing, minimum: 0.25) end) =~
             "unknown_part"
  end

  test "containment keeps its own units and shows the excess" do
    ledge = Smith.box(4, 10, 1, at: {18, 0, 0})
    plate = Smith.box(20, 10, 4)
    message = message(fn -> assert_contained(%{ledge: ledge, plate: plate}, :ledge, :plate) end)
    assert message =~ "Requirement failed: ledge contained in plate"
    assert message =~ "outside 20 mm³"
    assert_contained(%{ledge: ledge, plate: Smith.box(22, 10, 4)}, :ledge, :plate)

    face = %{face: Smith.Sketch.rectangle(30, 10), plate: plate}
    assert message(fn -> assert_contained(face, :face, :plate) end) =~ "mm²"
  end

  test "a blocked joint names the obstacle and opens the review at the offending pose", %{
    tmp_dir: dir
  } do
    message =
      message(fn ->
        assert_travel(slide(),
          joint: :travel,
          offset: {0, 56},
          against: [:stop, :base],
          minimum: 0.25,
          method: :sampled,
          resolution: 2
        )
      end)

    assert message =~ "Requirement failed: travel of travel against base, stop"
    assert message =~ "stop"
    assert message =~ "first contact offset 48 mm"
    assert message =~ "first interference offset 50 mm"
    assert report(dir)["first_interference"]["at"] == 50

    assert [scene] = review(dir)["variants"]
    assert [%{"id" => "travel", "min" => 0, "max" => 56}] = scene["controls"]
    violation = Enum.find(scene["scenes"], &(&1["name"] =~ "First violation"))
    assert violation["pose"]["travel"] == 48
    assert violation["highlight"] == ["stop"]
    assert [%{"kind" => "travel", "events" => events}] = scene["inspections"]
    assert Enum.any?(events, &(&1["kind"] == "first_interference" and &1["mesh"]))
  end

  test "descending joint ranges report absolute coordinates" do
    arm =
      Assembly.new(:arm)
      |> Assembly.part(:post, Smith.box(1, 1, 1, at: {0, -9, 0}))
      |> Assembly.part(:lever, Smith.box(10, 1, 1))
      |> Assembly.joint(:axis, on: :post)
      |> Assembly.joint(:pin, on: :lever)
      |> Assembly.connect(:pin, to: :axis, kind: :revolute, angle: 30)

    message =
      message(fn ->
        assert_travel(arm,
          joint: :pin,
          angle: {90, -90},
          against: :post,
          method: :sampled,
          resolution: 1
        )
      end)

    assert [_, angle] = Regex.run(~r/first interference angle (-[\d.]+)°/, message)
    assert {angle, ""} = Float.parse(angle)
    assert angle >= -90 and angle <= -60
  end

  test "free travel shows the moving body where it hits", %{tmp_dir: dir} do
    message =
      message(fn ->
        assert_travel(pin(0),
          against: %{stop: Smith.box(1, 4, 4, at: {9, 0, 0})},
          direction: {1, 0, 0},
          distance: 8,
          method: :sampled,
          resolution: 1
        )
      end)

    assert message =~ "first interference 6 mm along the path"
    scenes = review(dir)["variants"]
    assert [start, hit] = scenes
    assert Enum.map(start["items"], & &1["key"]) == ["moving", "stop"]
    assert hit["name"] =~ "First interference"
    assert Enum.map(hit["items"], & &1["key"]) == ["moving", "stop", "overlap"]
  end

  test "an unresolved path is not reported as a violation" do
    # The faces slide in contact, so no positive bound exists at any resolution.
    sliding = [against: %{rail: Smith.box(20, 4, 1, at: {0, 0, -1})}, direction: {1, 0, 0}]

    message = message(fn -> assert_travel(pin(0), sliding ++ [distance: 8, resolution: 0.5]) end)
    assert message =~ "Requirement not established: travel"
    assert message =~ "inconclusive_travel"
    assert message =~ "0 to 8 mm against rail"
    assert message =~ "method: :sampled if the parts slide in contact"
    refute message =~ "Requirement failed"
    assert_travel(pin(0), sliding ++ [distance: 8, resolution: 0.5, method: :sampled])
  end

  test "first contact locates a stop without claiming that it holds" do
    opts = [joint: :travel, offset: {0, 56}, against: :stop, resolution: 0.02]
    check = assert_first_contact(slide(), opts ++ [expected: 48, tolerance: 0.05])
    assert_in_delta check.measured, 48, 0.05

    early =
      message(fn -> assert_first_contact(slide(), opts ++ [expected: 50, tolerance: 0.1]) end)

    assert early =~ "Requirement failed: first contact of travel with stop"
    assert early =~ "expected offset 50 mm ± 0.1 mm"
    assert early =~ "unexpected_contact"

    missing = Keyword.merge(opts, offset: {0, 40}, expected: 30, tolerance: 0.1)
    absent = message(fn -> assert_first_contact(slide(), missing) end)
    assert absent =~ "no_contact"
    refute absent =~ "measured"
  end

  test "free first contact uses named obstacles" do
    opts = [direction: {1, 0, 0}, distance: 8, expected: 5, tolerance: 0.1]
    stop = Smith.box(1, 4, 4, at: {9, 0, 0})
    check = assert_first_contact(pin(0), opts ++ [against: %{stop: stop}])
    assert_in_delta check.measured, 5, 0.1

    assert message(fn ->
             assert_first_contact(pin(0), opts ++ [against: %{stop: stop, other: stop}])
           end) =~ "exactly one"
  end

  test "blocked travel takes twenty steps, whatever the size of a turning part" do
    for length <- [4, 40], kind <- [[angle: 30], [angle: -30]] do
      bar = Smith.box(length, 1, 1)
      wall = Smith.box(2 * length, 1, 1, at: {0, if(kind == [angle: 30], do: 1.2, else: -1.2), 0})
      turn = [axis: {0, 0, 1}, origin: {0, 0, 0}, against: wall] ++ kind
      travel = assert_blocked(bar, turn)
      assert travel.analysis.evaluations == 21
      assert travel.analysis.resolution < length * 0.03
    end
  end

  test "blocked travel needs material in the way, not just a touch" do
    # 0.4 mm of play before the stop.
    held = [joint: :travel, offset: {47.6, 48.5}, against: [:stop]]
    travel = assert_blocked(slide(47.6), held)
    assert travel.first_interference.at <= 0.9

    free =
      message(fn ->
        assert_blocked(slide(40), joint: :travel, offset: {40, 47}, against: [:stop])
      end)

    assert free =~ "Requirement failed: travel of travel is blocked by stop"
    assert free =~ "nothing obstructed the sampled poses"
    assert free =~ "offset 40 to 47 mm"

    # Ending in contact does not stop anything.
    touch = [joint: :travel, offset: {40, 48}, against: [:stop]]
    assert message(fn -> assert_blocked(slide(40), touch) end) =~ "nothing obstructed"

    # A design that already collides at the start is broken, not retained.
    start =
      message(fn ->
        assert_blocked(slide(50), joint: :travel, offset: {50, 52}, against: [:stop])
      end)

    assert start =~ "already interferes at the start"
  end

  test "several checks report every problem and distinguish errors", %{tmp_dir: dir} do
    {:ok, block} = Smith.evaluate(block())
    {:ok, stale} = Measure.extent(pin(0), :x)

    message =
      message(fn ->
        assert_inspection(%{pin: pin(20.1), block: block},
          checks: [
            {:topology, :block, :solids, expected: 1},
            {:clearance, :pin, :block, minimum: 0.25, tolerance: 0},
            {:measurement, :block, stale, expected: 4, tolerance: 0},
            {:bounds, :pin, {{0, 0, 0}, {22, 4, 4}}, tolerance: 0}
          ]
        )
      end)

    assert message =~ "Requirement not established: 3 of 4 checks did not pass"
    assert message =~ "[2] failed · clearance of pin and block"
    assert message =~ "[3] error · measurement"
    assert message =~ "revision_mismatch"
    assert message =~ "[4] failed · bounds of pin"
    assert message =~ "beyond by 2.1 mm"
    assert length(report(dir)["checks"]) == 4
  end

  test "nothing to check is never a pass" do
    for opts <- [[], [checks: []]] do
      assert message(fn -> assert_inspection(%{pin: pin(0)}, opts) end) =~ "no checks"
    end

    broken = Smith.box(0, 1, 1)
    message = message(fn -> assert_clearance(%{a: broken, b: pin(0)}, :a, :b, minimum: 0) end)
    assert message =~ "Requirement not established: clearance of a and b"
    assert message =~ "box"
    assert message =~ "invalid_argument"

    assert message(fn -> assert_clearance(%{a: pin(0)}, :a, :b, minimum: 0) end) =~
             "unknown_model"

    assert message(fn -> assert_travel(pin(0), distance: 3) end) =~ "invalid_options"
    assert message(fn -> evaluate!(broken) end) =~ "invalid_argument"
  end

  test "printability names the profile rule that failed", %{tmp_dir: dir} do
    profile = Smith.PrintProfile.new(:bench, minimum_wall: 0.84)
    fin = Smith.box(10, 0.5, 5)

    message =
      message(fn -> assert_printability(fin, profile: profile, checks: [:wall_thickness]) end)

    assert message =~ "Requirement failed: printability with profile bench"
    assert message =~ "wall_thickness"
    assert message =~ "measured 0.5 mm"
    assert message =~ "at least 0.84 mm"
    assert "review.html" in artifacts(dir)
    assert_printability(Smith.box(10, 2, 5), profile: profile, checks: [:wall_thickness])
  end

  test "an unreviewable source keeps the original failure and its JSON", %{tmp_dir: dir} do
    sources = %{"not a member name" => pin(20.1), "block" => block()}

    message =
      message(fn -> assert_clearance(sources, "not a member name", "block", minimum: 1) end)

    assert message =~ "short by 0.9 mm"
    assert message =~ "Review not written: "
    assert artifacts(dir) == ["report.json"]
  end

  test "each failure in a test keeps its own directory", %{tmp_dir: dir} do
    for x <- [20.1, 20.2],
        do: message(fn -> assert_clearance(%{a: pin(x), b: block()}, :a, :b, minimum: 1) end)

    assert length(Path.wildcard(Path.join(dir, "*/report.json"))) == 2
  end

  test "hardware references take part in the review of a failure", %{tmp_dir: dir} do
    board =
      slide(20)
      |> Assembly.reference(:screw, Smith.cylinder(1, 6, at: {45, 15, 5}))

    message(fn ->
      assert_travel(board,
        joint: :travel,
        offset: {20, 40},
        against: :screw,
        method: :sampled,
        resolution: 1
      )
    end)

    assert [scene] = review(dir)["variants"]
    assert "screw" in Enum.map(scene["items"], & &1["key"])
  end

  describe "without a test directory" do
    @describetag tmp_dir: false
    test "failures still explain themselves" do
      message =
        message(fn -> assert_clearance(%{a: pin(20.1), b: block()}, :a, :b, minimum: 1) end)

      assert message =~ "short by 0.9 mm"
      refute message =~ "Report:"
    end
  end

  # Each of these once passed, or named the wrong geometry, for an unintended reason.
  test "ambiguous obstacles are refused instead of silently dropped" do
    twice = [joint: :travel, offset: {0, 56}, against: :base, against: :stop, resolution: 1]
    contact = twice ++ [expected: 48, tolerance: 0.1]

    for fun <- [
          fn -> assert_travel(slide(), twice) end,
          fn -> assert_blocked(slide(), twice) end,
          fn -> assert_first_contact(slide(), contact) end
        ] do
      message = message(fun)
      assert message =~ "Requirement not established"
      assert message =~ "invalid_options"
    end

    # A joint moves within its assembly, so a separate body would be ignored.
    far = %{stop: pin(1000)}
    opts = [joint: :travel, offset: {0, 56}, against: far, expected: 48, tolerance: 0.1]
    assert message(fn -> assert_first_contact(slide(), opts) end) =~ "not established"
  end

  test "first contact accepts one obstacle under any name" do
    opts = [direction: {1, 0, 0}, distance: 8, expected: 5, tolerance: 0.1]
    stop = Smith.box(1, 4, 4, at: {9, 0, 0})

    for against <- [stop, [stop], %{"moving" => stop}, %{stop: stop}] do
      check = assert_first_contact(pin(0), opts ++ [against: against])
      assert_in_delta check.measured, 5, 0.1
    end

    # A failed evaluation is not a body named :error.
    for against <- [[{:error, stop}], {:error, stop}, [{1, 2, 3}], [], nil, :stop] do
      message = message(fn -> assert_first_contact(pin(0), opts ++ [against: against]) end)
      assert message =~ "Requirement not established"
    end
  end

  test "names are looked up exactly as given" do
    sources = %{"123" => pin(0), "stop" => pin(10)}
    assert message(fn -> assert_clearance(sources, 123, :stop, minimum: 5) end) =~ "invalid_name"
    blank = Map.put(sources, "", pin(0))
    assert message(fn -> assert_clearance(blank, nil, :stop, minimum: 5) end) =~ "invalid_name"
    assert message(fn -> assert_contained(sources, ["123"], :stop) end) =~ "invalid_name"
  end

  test "an unwritable report does not replace the requirement failure" do
    checks = [{:topology, :part, :solids, expected: 2}]
    sources = %{<<255>> => pin(5), part: pin(0)}
    message = message(fn -> assert_inspection(sources, checks: checks) end)
    assert message =~ "Requirement failed"
    assert message =~ "Report not written"
  end

  test "retention has its own verdict in the result and the report", %{tmp_dir: dir} do
    held = [joint: :travel, offset: {47.6, 48.5}, against: :stop]
    assert %{kind: :blocked, status: :passed, reason: nil} = assert_blocked(slide(47.6), held)

    free = [joint: :travel, offset: {40, 47}, against: :stop]
    message(fn -> assert_blocked(slide(40), free) end)
    assert %{"kind" => "blocked", "status" => "failed", "reason" => "unobstructed"} = report(dir)

    # The review must not show the clear path as a passed requirement.
    assert [scene] = review(dir)["variants"]
    assert [%{"kind" => "blocked", "status" => "failed"}] = scene["inspections"]
    assert [%{"name" => "End of path · offset 47 mm"}] = scene["scenes"]
  end

  test "retention separates a missing obstruction from an undecided path" do
    # Sliding in contact leaves the adaptive method without a bound.
    rail = %{rail: Smith.box(40, 4, 4, at: {0, 4, 0})}
    opts = [direction: {1, 0, 0}, distance: 8, resolution: 0.5, against: rail]
    message = message(fn -> assert_blocked(pin(0), opts ++ [method: :adaptive]) end)
    assert message =~ "Requirement not established"
    assert message =~ "inconclusive_travel"
    assert message =~ "unresolved"

    # A clearance requirement is a different question and would confuse this one.
    assert message(fn -> assert_blocked(pin(0), opts ++ [minimum: 0.25]) end) =~ "assert_travel"

    # An observed obstruction settles the question, however little was examined.
    opts = [direction: {1, 0, 0}, distance: 6, max_evaluations: 2, against: %{stop: pin(5)}]
    assert %{status: :passed} = assert_blocked(pin(0), opts)
  end

  test "a model is evaluated once, and its first error is the one reported" do
    parent = self()

    selector =
      Smith.Selector.parallel(:z)
      |> Smith.Selector.where(fn _ ->
        send(parent, :selected)
        true
      end)

    broken = pin(0) |> Smith.fillet(radius: 0.5, edges: selector, count: 3)
    opts = [direction: {1, 0, 0}, distance: 1, against: %{stop: pin(20)}]
    assert message(fn -> assert_travel(broken, opts) end) =~ "the model could not be built"
    count = fn count -> receive(do: (:selected -> count.(count) + 1), after: (0 -> 0)) end
    assert count.(count) <= 12
  end

  test "one model is not mistaken for a map of named models" do
    checks = [{:topology, :part, :solids, expected: 1}]
    message = message(fn -> assert_inspection(pin(0), checks: checks) end)
    assert message =~ "Requirement not established"
  end

  test "sampled coverage counts evaluations and claims spacing only when complete" do
    obstacles = %{one: pin(20), two: pin(30)}
    opts = [direction: {1, 0, 0}, distance: 8, method: :sampled, against: obstacles]

    message = message(fn -> assert_travel(pin(0), opts ++ [minimum: 9, resolution: 1]) end)
    assert message =~ "sampled at most 1 mm apart, nothing between the poses"

    limited = opts ++ [resolution: 0.1, max_evaluations: 4]
    message = message(fn -> assert_travel(pin(0), limited) end)
    assert message =~ "coverage incomplete after 4 evaluations"
  end

  test "an undecided printability check says why" do
    message =
      message(fn ->
        assert_printability(Smith.box(3, 4, 5), checks: [:bridges], max_samples: 1)
      end)

    assert message =~ "Requirement not established"
    assert message =~ "sample_limit"
  end

  test "a joint check inside a larger inspection offers its failing pose", %{tmp_dir: dir} do
    travel =
      {:travel, :fixture, [:stop],
       joint: :travel, offset: {40, 56}, method: :sampled, resolution: 2, tolerance: 0}

    message(fn -> assert_inspection(%{fixture: slide()}, checks: [travel]) end)
    assert [scene] = review(dir)["variants"]
    assert [%{"name" => "First interference" <> _} | _] = scene["scenes"]
    assert scene["controls"] != []
  end

  describe "assert_sequence/3" do
    # A lid held by a catch, over a tray that lifts out.
    defp latch(opts \\ []) do
      up = Plane.xy()

      Assembly.new(:latch)
      |> Assembly.part(:base, Smith.box(40, 10, 1))
      |> Assembly.part(:lid, Smith.box(20, 10, 2, at: {0, 0, 10}))
      |> Assembly.part(:catch, Smith.box(2, 10, 4, at: {opts[:catch] || 21, 0, 9}))
      |> Assembly.part(:tray, Smith.box(18, 8, 6, at: {1, 1, 2}))
      |> Assembly.joint(:rail, on: :base, at: Plane.yz())
      |> Assembly.joint(:floor, on: :base, at: up)
      |> Assembly.joint(:slide, on: :lid, at: Plane.yz())
      |> Assembly.joint(:press, on: :catch, at: up)
      |> Assembly.joint(:lift, on: :tray, at: up)
      |> Assembly.connect(:slide, to: :rail, kind: :linear, limits: [offset: {0, 40}])
      |> Assembly.connect(:press, to: :floor, kind: :linear, limits: [offset: {-5, 0}])
      |> Assembly.connect(:lift, to: :floor, kind: :linear, limits: [offset: {0, 30}])
    end

    defp opening(press \\ -4) do
      Motion.new()
      |> Motion.move([press: press], name: "Press the catch")
      |> Motion.move([slide: 25], name: "Slide the lid")
      |> Motion.move([lift: 20], name: "Lift the tray")
    end

    test "returns the report when every phase is clear", %{tmp_dir: dir} do
      report = assert_sequence(latch(), opening(), minimum: 0.5, resolution: 0.5)
      assert %{kind: :sequence, status: :passed} = report
      assert report.analysis.coverage == :continuous
      assert artifacts(dir) == []
    end

    test "names the pair, phase and pose that collide, and opens the review there", %{
      tmp_dir: dir
    } do
      message = message(fn -> assert_sequence(latch(), opening(-2), resolution: 0.5) end)

      assert message =~
               ~s(Requirement failed: motion of catch and lid in phase 2 of 3, "Slide the lid")

      assert message =~ ~r/overlap [\d.]+ mm³, \d+(\.\d+)?% into the phase/
      assert message =~ ~r/pose lift 0 mm, press -2 mm, slide 1\.\d+ mm/
      assert message =~ "required no overlap"
      refute message =~ "next"

      assert %{"kind" => "sequence", "status" => "failed"} = report(dir)
      assert [%{"sequence" => sequence, "controls" => controls}] = review(dir)["variants"]
      assert [%{"name" => "Catch and lid collide", "phase" => 1} = event | _] = sequence["events"]
      assert Enum.sort(event["highlight"]) == ["catch", "lid"]

      assert Enum.map(sequence["phases"], & &1["name"]) ==
               ["Press the catch", "Slide the lid", "Lift the tray"]

      assert Enum.map(controls, & &1["id"]) |> Enum.sort() == ["lift", "press", "slide"]
    end

    test "a tight gap reports its shortfall and other problems", %{tmp_dir: _} do
      message =
        message(fn -> assert_sequence(latch(), opening(), minimum: 1.5, resolution: 0.5) end)

      # The tray stands 1 mm above the base, and the lid starts 1 mm from the catch.
      assert message =~ "gap 1 mm"
      assert message =~ "required at least 1.5 mm"
      assert message =~ "also failed"
    end

    test "the review shows the overlap, not the moment the gap became too small", %{tmp_dir: dir} do
      motion = opening(-2)
      message = message(fn -> assert_sequence(latch(), motion, minimum: 0.5, resolution: 0.5) end)
      assert message =~ ~r/gap 0\.\d+ mm.*then overlap/s
      assert [%{"sequence" => %{"events" => [first | _]}}] = review(dir)["variants"]
      assert first["name"] == "Catch and lid collide"
      assert_in_delta 25 * first["progress"], 1.1, 0.1
    end

    test "following the suggested resolution settles the question" do
      # A cube passes a ball at a distance of 10√2 - 10 mm, about 4.142 mm.
      stage =
        Assembly.new(:stage)
        |> Assembly.part(:rail, Smith.box(1, 1, 1, at: {0, 0, -99}))
        |> Assembly.part(:cube, Smith.box(2, 2, 2))
        |> Assembly.part(:ball, Smith.sphere(10, at: {1, 12, 12}))
        |> Assembly.joint(:guide, on: :rail, at: Plane.yz())
        |> Assembly.joint(:slide, on: :cube, at: Plane.yz())
        |> Assembly.connect(:slide, to: :guide, kind: :linear)

      motion = Motion.move(Motion.new(), slide: 10)

      for {minimum, tolerance} <- [{4.1, 0.05}, {4.15, 0.05}, {4, 1.0e-6}] do
        ask = [minimum: minimum, tolerance: tolerance]
        message = message(fn -> assert_sequence(stage, motion, [resolution: 1] ++ ask) end)
        assert [_, finer] = Regex.run(~r/next try resolution: ([\d.]+) or less/, message)
        {finer, ""} = Float.parse(finer)
        assert assert_sequence(stage, motion, [resolution: finer] ++ ask)
      end

      exact = [minimum: 4.1421354, tolerance: 0, resolution: 1]
      message = message(fn -> assert_sequence(stage, motion, exact) end)
      assert message =~ "next the gap is at the minimum; lower minimum: or widen the gap"
    end

    test "touching parts are undecided until they are declared" do
      touching = latch(catch: 35) |> Assembly.part(:shim, Smith.box(4, 10, 1, at: {4, 0, 12}))
      motion = Motion.move(Motion.new(), slide: 10)

      message = message(fn -> assert_sequence(touching, motion, resolution: 1) end)
      assert message =~ "Requirement not established: motion of lid and shim in phase 1 of 1"
      assert message =~ "reason :inconclusive_travel"
      assert message =~ "next declare contact: [lid: :shim] if they are meant to touch"

      assert assert_sequence(touching, motion, resolution: 1, contact: [lid: :shim])
    end

    test "a part that stops short is not engaged" do
      motion = &Motion.move(Motion.new(), [slide: &1], engage: [lid: :catch])
      assert assert_sequence(latch(), motion.(1), resolution: 0.5)
      message = message(fn -> assert_sequence(latch(), motion.(0.6), resolution: 0.5) end)
      assert message =~ "reason :not_engaged"
      assert message =~ "gap 0.4 mm"
      assert message =~ "required touching when the phase ends"
    end

    test "a sequence that cannot be asked is not a design failure" do
      wrong = Motion.move(Motion.new(), slied: 10)
      message = message(fn -> assert_sequence(latch(), wrong, resolution: 1) end)
      assert message =~ "Requirement not established: motion sequence"
      assert message =~ "reason :unknown_joint"
      assert message =~ "step 1"
      assert message =~ "part slied"

      still = Motion.move(Motion.new(), slide: 0)
      message = message(fn -> assert_sequence(latch(), still, resolution: 1) end)
      assert message =~ "reason :no_moving_pairs"
    end
  end

  describe "assert_tolerance/3" do
    @fit [rail: {12, 0.1}, slot: {12.6, 0.15}]

    defp fit(minimum, extra \\ []) do
      gap = fn d ->
        %{gap: %Measure{kind: :linear, value: (d.slot - d.rail) / 2, unit: :mm, points: []}}
      end

      assert_tolerance(
        @fit,
        gap,
        [assume: :worst_at_limits, requirements: [gap: [minimum: minimum]]] ++ extra
      )
    end

    defp slot_and_rail(d) do
      slot =
        Smith.box(20, 14, 5)
        |> Smith.cut(Smith.box(20, d.slot, 5, at: {0, (14 - d.slot) / 2, 0}))

      %{slot: slot, rail: Smith.box(20, d.rail, 5, at: {0, (14 - d.rail) / 2, 0})}
    end

    test "returns the report when the fit holds", %{tmp_dir: dir} do
      assert %Smith.Tolerance{status: :passed, coverage: :worst_case} = fit(0.15)
      assert artifacts(dir) == []
    end

    test "names the worst design and what would fix it", %{tmp_dir: dir} do
      message = message(fn -> fit(0.25) end)
      assert message =~ "Requirement failed: gap across tolerances"
      assert message =~ "worst 0.175 mm at rail 12.1, slot 12.45"
      assert message =~ "required at least 0.25 mm"
      assert message =~ "short by 0.075 mm"
      assert message =~ "nominal 0.3 mm"
      assert message =~ "coverage all combinations of limits, 9 designs"

      assert message =~
               "slot moves it 0.15 mm; about +0.15 on its nominal would fix it (estimate)"

      assert message =~ "rail moves it 0.1 mm; about -0.15 on its nominal would fix it (estimate)"
      # Numbers alone have nothing to draw, which is not a problem to report.
      assert artifacts(dir) == ["report.json"]
      refute message =~ "Review"
      assert report(dir)["kind"] == "tolerance"
    end

    test "draws the nominal beside the worst design when given a model", %{tmp_dir: dir} do
      message = message(fn -> fit(0.25, model: &slot_and_rail/1) end)
      assert message =~ "review.html"

      assert ["Nominal", "Worst gap: rail 12.1, slot 12.45"] =
               Enum.map(review(dir)["variants"], & &1["name"])
    end

    test "a model that cannot be drawn does not hide the failure" do
      message = message(fn -> fit(0.25, model: fn _ -> raise "no" end) end)
      assert message =~ "short by 0.075 mm"
      assert message =~ "Review not written: "
    end

    test "overlap is reported by volume without an invented shortfall" do
      message =
        message(fn ->
          assert_tolerance(
            [rail: {12, 0.1}, slot: {12.1, 0.15}],
            fn d ->
              parts = slot_and_rail(d)
              %{gap: Inspection.clearance(parts.rail, against: parts.slot)}
            end,
            assume: :worst_at_limits,
            requirements: [gap: [minimum: 0]]
          )
        end)

      assert message =~ "worst overlap 15 mm³ at rail 12.1, slot 11.95"
      refute message =~ "short by"
      refute message =~ "estimate"
    end

    test "an undecided analysis is not reported as a bad design" do
      dip = fn d -> %{gap: 0.2 + (d.x - 0.02) ** 2} end
      opts = [assume: :worst_at_limits, requirements: [gap: [minimum: 0.2]]]
      message = message(fn -> assert_tolerance([x: {0, 0.1}], dip, opts) end)
      assert message =~ "Requirement not established: gap across tolerances"
      assert message =~ "reason :assumption_contradicted"
      assert message =~ "next use assume: :nothing"

      broken = fn d -> if d.x > 0, do: {:error, :empty_shape}, else: %{gap: 1} end
      message = message(fn -> assert_tolerance([x: {0, 0.1}], broken, opts) end)
      assert message =~ "Requirement not established: gap across tolerances"
      assert message =~ "could not evaluate x 0.1: :empty_shape"

      message = message(fn -> assert_tolerance([x: {0, nil}], dip, opts) end)
      assert message =~ "Requirement not established: tolerance analysis"
      assert message =~ ":unmeasured_variation"
      assert message =~ "Smith.Calibration.spread/2"

      message =
        message(fn -> assert_tolerance([x: {0, 1}], dip, Keyword.delete(opts, :assume)) end)

      assert message =~ ":missing_assumption"
    end

    test "a spread wider than the requirement asks for tighter parts, not a shift" do
      message =
        message(fn ->
          assert_tolerance([x: {0, 1}], &%{r: &1.x},
            assume: :worst_at_limits,
            requirements: [r: [minimum: 0, maximum: 1]]
          )
        end)

      assert message =~ "x moves it 2"
      refute message =~ "estimate"
      assert message =~ "next reduce the variation; results span 2 and the requirement allows 1"
    end

    test "several problems are listed together" do
      message =
        message(fn ->
          assert_tolerance(@fit, &%{gap: &1.slot - &1.rail, width: &1.slot, ok: 1},
            assume: :worst_at_limits,
            requirements: [gap: [minimum: 0.5], width: [maximum: 12.7], ok: [minimum: 0]]
          )
        end)

      assert message =~ "2 of 3 responses across tolerances"
      assert message =~ "gap"
      assert message =~ "required at most 12.7"
      assert message =~ "over by 0.05"
    end
  end
end
