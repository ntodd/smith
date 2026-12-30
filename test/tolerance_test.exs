defmodule Smith.ToleranceTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Smith.{Inspection, Tolerance}

  @rail [rail: {12, 0.1}, slot: {12.6, 0.15}]
  @limits [assume: :worst_at_limits]

  defp gap(d), do: %{gap: (d.slot - d.rail) / 2}
  defp only(report), do: hd(report.responses)

  defp analyze!(inputs, fun, opts) do
    assert {:ok, %Tolerance{} = report} = Tolerance.analyze(inputs, fun, @limits ++ opts)
    report
  end

  test "a sliding fit reports its nominal, both extremes and the margin" do
    report = analyze!(@rail, &gap/1, requirements: [gap: [minimum: 0.15]])
    assert %{status: :passed, reason: nil, coverage: :worst_case, errors: []} = report
    gap = only(report)
    assert_in_delta gap.nominal, 0.3, 1.0e-12
    assert_in_delta gap.low.value, 0.175, 1.0e-12
    assert_in_delta gap.high.value, 0.425, 1.0e-12
    assert gap.low.inputs == %{rail: 12.1, slot: 12.45}
    assert gap.high.inputs == %{rail: 11.9, slot: 12.75}
    assert gap.limit == :minimum
    assert_in_delta gap.margin, 0.025, 1.0e-12
    assert gap.worst == gap.low

    # Slot 0.15/2 per side moves the gap by 0.15 over its full band, rail by 0.1.
    assert [%{input: :slot} = slot, %{input: :rail} = rail] = gap.sensitivities
    assert_in_delta slot.rate, 0.5, 1.0e-9
    assert_in_delta slot.effect, 0.15, 1.0e-9
    assert_in_delta rail.rate, -0.5, 1.0e-9
    assert_in_delta rail.effect, 0.1, 1.0e-9
    assert slot.estimated_shift == nil
  end

  test "a failed fit estimates the change to each nominal that would restore it" do
    report = analyze!(@rail, &gap/1, requirements: [gap: [minimum: 0.25]])
    assert report.status == :failed
    gap = only(report)
    assert_in_delta gap.margin, -0.075, 1.0e-12
    [slot, rail] = gap.sensitivities
    assert_in_delta slot.estimated_shift, 0.15, 1.0e-9
    assert_in_delta rail.estimated_shift, -0.15, 1.0e-9

    # For a linear stack the estimate is exact, but only a new analysis shows that.
    moved = [rail: {12, 0.1}, slot: {12.6 + slot.estimated_shift, 0.15}]
    fixed = analyze!(moved, &gap/1, requirements: [gap: [minimum: 0.25]])
    assert fixed.status == :passed
    assert_in_delta only(fixed).margin, 0, 1.0e-9
  end

  test "a maximum is checked at the other extreme, and the tighter limit is reported" do
    report = analyze!(@rail, &gap/1, requirements: [gap: [minimum: 0.1, maximum: 0.4]])
    gap = only(report)
    assert %{status: :failed, limit: :maximum, minimum: 0.1, maximum: 0.4} = gap
    assert_in_delta gap.margin, -0.025, 1.0e-12
    assert gap.worst == gap.high
    shifts = Map.new(gap.sensitivities, &{&1.input, &1.estimated_shift})
    assert_in_delta shifts.slot, -0.05, 1.0e-9
    assert_in_delta shifts.rail, 0.05, 1.0e-9
  end

  test "no single shift is suggested when the spread is wider than the allowed range" do
    opts = [requirements: [r: [minimum: 0, maximum: 1]]]
    report = analyze!([x: {0, 1}], &%{r: &1.x}, opts)

    assert %{status: :failed, sensitivities: [%{effect: 2.0, estimated_shift: nil}]} =
             only(report)

    # The same requirement can be met by a shift once the spread fits inside it.
    report = analyze!([x: {0, 0.4}], &%{r: &1.x}, opts)
    assert %{status: :failed, sensitivities: [%{estimated_shift: 0.4}]} = only(report)
  end

  test "one shared error cancels where two independent errors would add" do
    # The printer grows both walls together, so the pitch between them is unaffected.
    shared = fn d -> %{pitch: 30 + d.growth - d.growth, gap: 0.4 - 2 * d.growth} end
    report = analyze!([growth: {0, 0.1}], shared, requirements: [pitch: [minimum: 30]])
    assert %{status: :passed, margin: +0.0} = pitch = only(report)
    assert pitch.low.value == pitch.high.value

    separate = fn d -> %{pitch: 30 + d.a - d.b} end
    report = analyze!([a: {0, 0.1}, b: {0, 0.1}], separate, requirements: [pitch: [minimum: 30]])
    assert_in_delta only(report).margin, -0.2, 1.0e-12
  end

  test "asymmetric, one-sided and exact inputs keep their own limits" do
    inputs = [shaft: {8, {0.02, 0}}, bore: {8.1, {0, 0.05}}, shim: {0.03, 0}]
    calls = :counters.new(1, [])

    fun = fn d ->
      :counters.add(calls, 1, 1)
      %{play: d.bore - d.shaft - d.shim}
    end

    report = analyze!(inputs, fun, requirements: [play: [minimum: 0.05]])
    play = only(report)
    assert_in_delta play.nominal, 0.07, 1.0e-12
    assert_in_delta play.low.value, 0.07, 1.0e-12
    assert_in_delta play.high.value, 0.14, 1.0e-12
    # Nominal is a corner here, and an exact input adds no evaluations.
    assert report.evaluations == 4
    assert :counters.get(calls, 1) == 4
    refute Enum.any?(play.sensitivities, &(&1.input == :shim))
    assert report.inputs.shaft == %{nominal: 8.0, low: 7.98, high: 8.0}
  end

  test "limits that do not hold the extremes contradict the stated assumption" do
    dip = fn d -> %{gap: 0.2 + (d.x - 0.02) ** 2} end

    # A design known to fail stays failed, and the wrong assumption is not hidden by it.
    report = analyze!([x: {0, 0.1}], dip, requirements: [gap: [minimum: 0.205]])
    assert %{status: :failed, reason: :assumption_contradicted} = only(report)
    assert %{status: :error, reason: :assumption_contradicted} = report

    # Every inspected point meets the requirement, but the limits missed the minimum.
    report = analyze!([x: {0, 0.1}], dip, requirements: [gap: [minimum: 0.2]])
    assert report.status == :error
    assert report.reason == :assumption_contradicted
    assert %{status: :error, reason: :assumption_contradicted} = only(report)

    # A maximum is unaffected: its extreme really is at a limit.
    assert analyze!([x: {0, 0.1}], dip, requirements: [gap: [maximum: 0.25]]).status == :passed
  end

  test "a clearance contradicts the assumption at its low side even with only a maximum" do
    # The cubes coincide at x = 0, between the two limits.
    pair = fn d ->
      %{
        gap:
          Inspection.clearance(Smith.box(1, 1, 1), against: Smith.box(1, 1, 1, at: {d.x, 0, 0}))
      }
    end

    report = analyze!([x: {1.5, {5, 2}}], pair, requirements: [gap: [maximum: 6]])
    assert %{status: :error, reason: :assumption_contradicted} = report
    assert only(report).low.inputs == %{x: 1.5}
  end

  test "sampling keeps both limits however narrow a band is" do
    steep = fn d -> %{r: 1.0e10 * (d.x - 1)} end
    opts = [assume: :nothing, requirements: [r: [maximum: 1]]]
    assert {:ok, report} = Tolerance.analyze([x: {1, 4.0e-10}], steep, opts)
    assert %{status: :failed, evaluations: 3} = report

    # A grid larger than the budget is refused without being built.
    never = fn _ -> flunk("evaluated") end
    opts = opts ++ [levels: 1_000_000_000_000, max_evaluations: 2]
    assert {:error, :evaluation_limit} = Tolerance.analyze([x: {1, 1}], never, opts)
  end

  test "sampling never claims worst-case coverage" do
    opts = [assume: :nothing, requirements: [gap: [minimum: 0.1]]]
    assert {:ok, report} = Tolerance.analyze(@rail, &gap/1, opts)
    assert %{status: :passed, coverage: :sampled, evaluations: 9} = report

    # An off-center dip between the samples is exactly what `:sampled` warns about.
    dip = fn d -> %{gap: min(0.2, 200 * (d.x - 0.03) ** 2)} end
    opts = [assume: :nothing, requirements: [gap: [minimum: 0.05]]]

    assert {:ok, %{status: :passed, coverage: :sampled}} =
             Tolerance.analyze([x: {0, 0.1}], dip, opts)

    assert {:ok, %{status: :failed} = report} =
             Tolerance.analyze([x: {0, 0.1}], dip, opts ++ [levels: 21])

    assert_in_delta only(report).low.inputs.x, 0.03, 1.0e-9
  end

  test "interactions are caught because every combination of limits is evaluated" do
    # Varying one input at a time never goes below 0.9.
    fun = fn d -> %{r: 1 + 0.1 * (d.x + d.y) + 2 * d.x * d.y} end
    report = analyze!([x: {0, 1}, y: {0, 1}], fun, requirements: [r: [minimum: 0.5]])
    assert %{status: :failed} = r = only(report)
    assert_in_delta r.low.value, -1, 1.0e-12
    assert r.low.inputs.x == -r.low.inputs.y
  end

  test "a geometric overlap fails and is never treated as a measured distance" do
    fun = fn d ->
      slot =
        Smith.box(20, 14, 5) |> Smith.cut(Smith.box(20, d.slot, 5, at: {0, (14 - d.slot) / 2, 0}))

      rail = Smith.box(20, d.rail, 5, at: {0, (14 - d.rail) / 2, 0})
      %{gap: Inspection.clearance(rail, against: slot)}
    end

    report = analyze!(@rail, fun, requirements: [gap: [minimum: 0.15]])
    assert report.status == :passed
    assert_in_delta only(report).low.value, 0.175, 1.0e-9
    assert only(report).unit == :mm

    tight = [rail: {12, 0.1}, slot: {12.1, 0.15}]
    report = analyze!(tight, fun, requirements: [gap: [minimum: 0]])
    assert %{status: :failed, margin: nil} = gap = only(report)
    assert gap.worst.value == 0
    # 0.15 mm of interference across 20 x 5 mm.
    assert_in_delta gap.worst.interference_mm3, 15, 1.0e-6
    assert Enum.all?(gap.sensitivities, &(&1.rate == nil and &1.estimated_shift == nil))

    # A small enough gap is not achieved by intersecting the parts.
    report = analyze!(tight, fun, requirements: [gap: [maximum: 1]])
    assert only(report).status == :failed
  end

  test "an unbuildable or unmeasurable corner keeps its inputs and prevents a pass" do
    fun = fn
      %{x: x, y: y} when x > 1 and y > 1 -> %{gap: {:error, :boolean_failed}}
      _ -> %{gap: {:ok, 1}}
    end

    report = analyze!([x: {1, 0.1}, y: {1, 0.1}], fun, requirements: [gap: [minimum: 0.5]])
    assert %{status: :error, reason: :evaluation_failed} = report

    assert [%{response: :gap, reason: :boolean_failed, inputs: %{x: 1.1, y: 1.1}}] = report.errors
    assert only(report).status == :error

    # An unmeasurable nominal does not discard the corners that were measured.
    fun = fn %{x: x} -> %{gap: if(x == 0, do: {:error, :broken}, else: -1)} end
    report = analyze!([x: {0, 1}], fun, requirements: [gap: [minimum: 0]])
    assert [%{reason: :broken, inputs: %{x: +0.0}}] = report.errors
    assert %{status: :failed, margin: -1, nominal: nil} = only(report)

    # The whole evaluation can fail too, and a violation elsewhere is still visible.
    fun = fn %{x: x} -> if x > 1, do: {:error, :empty_shape}, else: %{gap: 0} end
    report = analyze!([x: {1, 0.1}], fun, requirements: [gap: [minimum: 0.5]])
    assert %{status: :error, errors: [%{response: nil, reason: :empty_shape}]} = report
    assert only(report).status == :failed
  end

  test "changing names, units or value types is an error, not a missing measurement" do
    for {bad, reason} <- [
          {%{other: 1}, :missing_response},
          {%{gap: %Smith.Measure{kind: :angle, value: 1, unit: :degrees, points: []}},
           :unit_mismatch},
          {%{gap: "wide"}, :invalid_response},
          {%{"gap" => 1}, :invalid_response},
          {:nothing, :invalid_response}
        ] do
      good = %{gap: %Smith.Measure{kind: :linear, value: 1, unit: :mm, points: []}}
      fun = fn %{x: x} -> if x > 1, do: bad, else: good end
      report = analyze!([x: {1, 0.1}], fun, requirements: [gap: [minimum: 0.5]])
      assert report.status == :error
      assert [%{reason: ^reason, inputs: %{x: 1.1}} | _] = report.errors
    end

    report = analyze!([x: {1, 0.1}], fn _ -> %{gap: 1} end, requirements: [typo: [minimum: 0.5]])
    assert %{status: :error, reason: :evaluation_failed} = report
    assert %{name: :typo, nominal: nil, low: nil, status: :error} = only(report)
  end

  test "responses without a requirement are reported but not judged" do
    fun = fn d -> Map.put(gap(d), :width, d.slot) end
    report = analyze!(@rail, fun, requirements: [gap: [minimum: 0.1]])
    assert report.status == :passed

    assert %{status: :unchecked, margin: nil} =
             width = Enum.find(report.responses, &(&1.name == :width))

    assert {width.low.value, width.high.value} == {12.45, 12.75}
  end

  test "a fit cannot be analyzed with unmeasured variation or no stated assumption" do
    profile = Smith.PrintProfile.preset(:pla)
    requirement = [requirements: [gap: [minimum: 0.1]]]
    inputs = [error: {0, profile.hole_variation}]

    assert {:error, :unmeasured_variation} =
             Tolerance.analyze(inputs, fn _ -> flunk("evaluated") end, @limits ++ requirement)

    assert {:error, :missing_assumption} = Tolerance.analyze(@rail, &gap/1, requirement)
  end

  test "invalid questions are rejected before anything is evaluated" do
    fun = fn _ -> flunk("evaluated") end
    ok = @limits ++ [requirements: [gap: [minimum: 0]]]

    for {inputs, opts} <- [
          {[], ok},
          {[x: 1], ok},
          {[x: {1, -0.1}], ok},
          {[x: {1, {0.1, -0.1}}], ok},
          {[x: {"1", 0.1}], ok},
          {[x: {1, 0.1}, x: {2, 0.1}], ok},
          {[{"x", {1, 0.1}}], ok},
          {@rail, @limits},
          {@rail, @limits ++ [requirements: []]},
          {@rail, @limits ++ [requirements: [gap: []]]},
          {@rail, @limits ++ [requirements: [gap: [minimum: 2, maximum: 1]]]},
          {@rail, @limits ++ [requirements: [gap: [minimum: "0"]]]},
          {@rail, @limits ++ [requirements: [gap: [at_least: 0]]]},
          {@rail, @limits ++ [requirements: [gap: [minimum: 0, tolerance: -1]]]},
          {@rail, [assume: :normal, requirements: [gap: [minimum: 0]]]},
          {@rail, ok ++ [levels: 5]},
          {@rail, [assume: :nothing, levels: 1, requirements: [gap: [minimum: 0]]]},
          {@rail, ok ++ [max_evaluations: 0]},
          {@rail, ok ++ [samples: 100]},
          {:rail, ok}
        ] do
      assert {:error, %Smith.Error{reason: :invalid_options}} =
               Tolerance.analyze(inputs, fun, opts)
    end

    assert {:error, %Smith.Error{reason: :invalid_options}} = Tolerance.analyze(@rail, :fun, ok)
  end

  test "the budget covers every evaluation and is checked first" do
    inputs = for i <- 1..9, do: {:"x#{i}", {0, 1}}
    sum = fn d -> %{sum: d |> Map.values() |> Enum.sum()} end
    # 2^9 corners, the nominal and each input alone at both limits.
    opts = [requirements: [sum: [minimum: -9]]]
    assert analyze!(inputs, sum, opts ++ [max_evaluations: 531]).evaluations == 531

    never = fn _ -> flunk("evaluated") end

    assert {:error, :evaluation_limit} =
             Tolerance.analyze(inputs, never, @limits ++ opts ++ [max_evaluations: 530])

    # A combinatorial request is refused without first being enumerated.
    many = for i <- 1..60, do: {:"x#{i}", {0, 1}}
    assert {:error, :evaluation_limit} = Tolerance.analyze(many, never, @limits ++ opts)

    grid = [assume: :nothing, levels: 9]
    assert {:error, :evaluation_limit} = Tolerance.analyze(many, never, grid ++ opts)
  end

  test "an exception in the model is not disguised as a measurement" do
    assert_raise KeyError, fn ->
      Tolerance.analyze(@rail, &%{gap: &1.slto}, @limits ++ [requirements: [gap: [minimum: 0]]])
    end
  end

  test "reports serialize with their inputs, coverage and problems" do
    fun = fn d ->
      if d.slot > 12.7,
        do: {:error, %Smith.Error{operation: :cut, step: 2, reason: :boolean_failed}},
        else: gap(d)
    end

    report = analyze!(@rail, fun, requirements: [gap: [minimum: 0.25]])
    assert {:ok, json} = Inspection.json(report)
    json = JSON.decode!(json)
    assert %{"schema_version" => 1, "kind" => "tolerance", "units" => "mm"} = json
    assert %{"status" => "error", "coverage" => "worst_case", "evaluations" => 9} = json
    assert json["inputs"]["rail"] == %{"high" => 12.1, "low" => 11.9, "nominal" => 12.0}
    assert [%{"name" => "gap", "status" => "failed", "limit" => "minimum"}] = json["responses"]

    assert %{"reason" => %{"operation" => "cut", "reason" => "boolean_failed"}} =
             hd(json["errors"])
  end

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))

  property "random parts within tolerance never exceed the reported extremes" do
    check all(
            coefficients <- list_of(integer(-30..30), length: 7),
            bands <- list_of(tuple({integer(0..20), integer(0..20)}), length: 3),
            requirement <- integer(-40..40),
            seed <- integer(),
            max_runs: @runs * 4
          ) do
      # Any response linear in each input separately has its extremes at the limits.
      [a, b, c, ab, ac, bc, abc] = Enum.map(coefficients, &(&1 / 10))

      fun = fn %{x: x, y: y, z: z} ->
        %{r: a * x + b * y + c * z + ab * x * y + ac * x * z + bc * y * z + abc * x * y * z}
      end

      inputs =
        Enum.zip_with([[:x, :y, :z], [1, -2, 3], bands], fn [name, nominal, {minus, plus}] ->
          {name, {nominal, {minus / 10, plus / 10}}}
        end)

      report = analyze!(inputs, fun, requirements: [r: [minimum: requirement]])
      r = only(report)
      rng = :rand.seed_s(:exsss, seed)

      Enum.reduce(1..200, rng, fn _, rng ->
        {point, rng} =
          Enum.map_reduce(report.inputs, rng, fn {name, i}, rng ->
            {u, rng} = :rand.uniform_s(rng)
            {{name, i.low + u * (i.high - i.low)}, rng}
          end)

        value = fun.(Map.new(point)).r
        assert value >= r.low.value - 1.0e-9 and value <= r.high.value + 1.0e-9
        if report.status == :passed, do: assert(value >= requirement - 1.0e-5)
        rng
      end)

      # The report is not merely conservative: each extreme is a part it can name.
      assert_in_delta fun.(r.low.inputs).r, r.low.value, 1.0e-12
      assert_in_delta fun.(r.high.inputs).r, r.high.value, 1.0e-12
      assert report.status == if(r.low.value + 1.0e-6 >= requirement, do: :passed, else: :failed)
    end
  end
end
