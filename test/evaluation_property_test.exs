defmodule Smith.EvaluationPropertyTest do
  # Both the snapshot cache and function call counts span processes.
  use ExUnit.Case, async: false
  use ExUnitProperties
  alias Smith.{Error, EvaluationPlan, IncrementalCache}

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  if @runs < 1, do: raise("SMITH_PROPERTY_RUNS must be positive")

  @native [box: 3, cut: 2, cut_many: 2, fillet: 3, fuse: 2, fuse_many: 2, from_brep: 1]

  setup do
    Code.ensure_loaded!(OCEx)
    session = :trace.session_create(__MODULE__, self(), [])

    on_exit(fn ->
      :trace.session_destroy(session)
      IncrementalCache.clear()
    end)

    for {name, arity} <- @native do
      assert :trace.function(session, {OCEx, name, arity}, true, [:call_count]) == 1
    end

    {:ok, trace: session}
  end

  defp count(trace, name) do
    {:call_count, n} =
      :trace.info(trace, {OCEx, name, Keyword.fetch!(@native, name)}, :call_count)

    n
  end

  # The planner may replay a failed batch sequentially. Count calls inside
  # an isolated trace session so merely planning a batch cannot pass.
  defp evaluate(trace, recipe, expected_calls) do
    before = Map.new(expected_calls, fn {name, _} -> {name, count(trace, name)} end)
    result = Smith.evaluate(recipe)

    for {name, n} <- expected_calls do
      actual = count(trace, name) - Map.fetch!(before, name)
      assert actual == n, "expected #{n} OCEx.#{name} calls, got #{actual}"
    end

    result
  end

  defp stepwise(base, operations) do
    assert {:ok, blank} = Smith.evaluate(base)

    Enum.reduce(operations, blank, fn {op, tool}, prior ->
      recipe = apply(Smith, op, [Smith.from_result(prior), tool])
      assert {:ok, result} = Smith.evaluate(recipe)
      result
    end)
  end

  # The number of batches and of single steps for boxes at these places. A box may
  # overlap one other in its batch, and a batch has at least three.
  defp expected_steps(places, {width, depth}) do
    crowded? = fn {x, y}, run ->
      Enum.count(run, fn {u, v} -> abs(x - u) < width and abs(y - v) < depth end) > 1
    end

    runs =
      Enum.reduce(places, [[]], fn place, [run | done] ->
        if crowded?.(place, run), do: [[place], run | done], else: [[place | run] | done]
      end)

    {short, long} = Enum.split_with(runs, &(length(&1) < 3))
    {length(long), length(Enum.concat(short))}
  end

  defp assert_same_geometry(a, b) do
    assert {:ok, va} = OCEx.volume(a.shape)
    assert {:ok, vb} = OCEx.volume(b.shape)
    assert_in_delta va, vb, 1.0e-7

    for {left, right} <- [{a.shape, b.shape}, {b.shape, a.shape}] do
      assert {:ok, delta} = OCEx.cut(left, right)
      assert {:ok, volume} = OCEx.volume(delta)
      assert_in_delta volume, 0, 1.0e-7
    end
  end

  property "automatic Boolean batches match separately evaluated steps", %{trace: trace} do
    position = tuple({integer(-3..22), integer(4..6)})

    check all(
            {op, batch} <- member_of([{:cut, :cut_many}, {:fuse, :fuse_many}]),
            width <- integer(3..6),
            x <- integer(1..8),
            offset <- member_of([0, 1, width, width + 1]),
            more <- list_of(position, min_length: 1, max_length: 3),
            max_runs: @runs
          ) do
      IncrementalCache.clear()
      base = Smith.box(20, 16, 4)
      tool = Smith.box(width, 4, 6)

      # Reuse the tool at equal, overlapping, touching or separated positions.
      # Three consecutive tools is the minimum run that Smith batches.
      places = [{x, 5}, {x + offset, 5} | more]
      tools = for {u, v} <- places, do: Smith.translate(tool, {u, v, -1})
      {batches, single} = expected_steps(places, {width, 4})

      # Only two boxes should be built, the blank and one shared tool.
      recipe = apply(Smith, op, [base, tools])
      assert {:ok, actual} = evaluate(trace, recipe, [{batch, batches}, {op, single}, {:box, 2}])
      assert_same_geometry(actual, stepwise(base, Enum.map(tools, &{op, &1})))
    end
  end

  test "a run of tools is one batch, whatever the tools are made of", %{trace: trace} do
    {:ok, kept} = Smith.box(2, 2, 6) |> Smith.fillet(edges: :all, radius: 0.2) |> Smith.evaluate()

    for tool <- [
          Smith.box(2, 2, 6) |> Smith.fillet(edges: {:parallel, :z}, radius: 0.5),
          Smith.box(2, 2, 6) |> Smith.chamfer(edges: :all, distance: 0.2),
          Smith.box(2, 2, 6) |> Smith.hole(on: :top, diameter: 1, through: :all),
          Smith.Sketch.circle(1) |> Smith.extrude(6),
          Smith.cylinder(1, 6) |> Smith.split(Smith.Plane.yz(), keep: :positive),
          Smith.from_result(kept)
        ],
        {op, batch} <- [cut: :cut_many, fuse: :fuse_many] do
      IncrementalCache.clear()
      base = Smith.box(20, 16, 4)
      tools = for x <- [3, 4, 9, 14], do: Smith.translate(tool, {x, 6, -1})
      assert {:ok, actual} = evaluate(trace, apply(Smith, op, [base, tools]), [{batch, 1}])
      assert {:ok, explicit} = Smith.evaluate(apply(Smith, batch, [base, tools]))
      assert_same_geometry(actual, explicit)
      assert_same_geometry(actual, stepwise(base, Enum.map(tools, &{op, &1})))
    end
  end

  test "tools that crowd each other are applied one at a time", %{trace: trace} do
    base = Smith.box(20, 16, 4)
    tool = Smith.box(2, 2, 6) |> Smith.fillet(edges: {:parallel, :z}, radius: 0.2)
    at = fn places -> for {x, y} <- places, do: Smith.translate(tool, {x, y, -1}) end

    for {places, batches, single} <- [
          # All in the same place, then each on top of the last few.
          {List.duplicate({1, 1}, 6), 0, 6},
          {for(i <- 1..6, do: {1 + i * 0.2, 1}), 0, 6},
          # Neighbours that overlap, that touch, and rows with a crowd between them.
          {for(i <- 1..6, do: {i * 1.5, 1}), 1, 0},
          {for(i <- 1..3, j <- 1..3, do: {i * 2, j * 2}), 1, 0},
          {[{1, 1}, {5, 1}, {9, 1}, {9, 1}, {9, 1}, {13, 1}, {1, 5}], 2, 0}
        ],
        {op, batch} <- [cut: :cut_many, fuse: :fuse_many] do
      IncrementalCache.clear()
      tools = at.(places)
      recipe = apply(Smith, op, [base, tools])
      assert {:ok, actual} = evaluate(trace, recipe, [{batch, batches}, {op, single}])
      assert_same_geometry(actual, stepwise(base, Enum.map(tools, &{op, &1})))
    end
  end

  test "flat tools crowd each other too", %{trace: trace} do
    # A disc has a box without any thickness.
    disc = fn x -> Smith.Sketch.circle(1, at: {x, 2}) |> Smith.evaluate() |> elem(1) end

    base =
      Smith.from_result(Smith.Sketch.rectangle(20, 4, at: {10, 2}) |> Smith.evaluate() |> elem(1))

    for {xs, batches, single} <- [
          {for(i <- 0..5, do: 5 + i * 0.1), 0, 6},
          {for(i <- 0..5, do: 2 + i * 3), 1, 0}
        ],
        {op, batch} <- [cut: :cut_many, fuse: :fuse_many] do
      IncrementalCache.clear()
      tools = Enum.map(xs, &Smith.from_result(disc.(&1)))
      recipe = apply(Smith, op, [base, tools])
      assert {:ok, actual} = evaluate(trace, recipe, [{batch, batches}, {op, single}])
      assert {:ok, area} = OCEx.area(actual.shape)
      assert {:ok, expected} = OCEx.area(stepwise(base, Enum.map(tools, &{op, &1})).shape)
      assert_in_delta area, expected, 1.0e-7
    end
  end

  test "a kept empty result can be used again after a group", %{trace: trace} do
    box = Smith.box(4, 4, 4)
    boxes = for x <- [1, 3, 5], do: Smith.box(1, 1, 6, at: {x, 1, -1})
    {:ok, result} = box |> Smith.cut(box) |> Smith.evaluate()
    empty = Smith.from_result(result)

    # The empty tool is applied alone, between the two groups.
    recipe = box |> Smith.cut(boxes ++ [empty | boxes]) |> Smith.fuse(empty)
    assert {:ok, _} = evaluate(trace, recipe, cut_many: 2, cut: 1, fuse: 1)

    # Nothing to group with an empty body.
    assert {:ok, actual} = evaluate(trace, Smith.fuse(empty, boxes), fuse_many: 0, fuse: 3)
    assert {:ok, volume} = OCEx.volume(actual.shape)
    assert_in_delta volume, 18, 1.0e-7
    assert {:ok, %{revision: revision}} = Smith.evaluate(empty)
    assert revision == result.revision
  end

  test "a tool is built once, also when its group fails", %{trace: trace} do
    base = Smith.box(10, 10, 10)
    good = for x <- [1, 4], do: Smith.box(1, 1, 1, at: {x, 1, 9.5})
    bad = Smith.box(2, 2, 2) |> Smith.fillet(edges: :all, radius: 9)
    nested = Enum.reduce(1..8, bad, fn _, tool -> Smith.cut(base, [tool | good]) end)
    assert {:error, %Error{step: 2, operation: :cut}} = evaluate(trace, nested, fillet: 1)

    # The line cannot be fused, so the steps around it run one at a time.
    rounded = fn x ->
      Smith.box(2, 2, 2, at: {x, 1, 9}) |> Smith.fillet(edges: :all, radius: 0.1)
    end

    line = Smith.line({0, 0, 0}, {2, 0, 0})
    recipe = Smith.fuse(base, [rounded.(1), line, rounded.(6)])

    assert {:error, %Error{step: 3, operation: :fuse, reason: :operation_failed}} =
             evaluate(trace, recipe, fillet: 2)
  end

  test "a tool that raises does so in its turn" do
    raises = %Smith.Model{operations: [{:arc, [1, 2, 3]}]}
    box = Smith.box(1, 1, 1)
    line = Smith.line({0, 0, 0}, {2, 0, 0})
    assert {:error, %Error{step: 3}} = box |> Smith.fuse([box, line, raises]) |> Smith.evaluate()

    assert_raise UndefinedFunctionError, fn ->
      box |> Smith.fuse([box, box, raises]) |> Smith.evaluate()
    end
  end

  test "a tool with a callback stays on its own, in its place", %{trace: trace} do
    parent = self()

    plain =
      for x <- [1, 4, 7],
          do: Smith.box(2, 2, 6, at: {x, 6, -1}) |> Smith.fillet(edges: :all, radius: 0.1)

    seen = fn name ->
      Smith.box(2, 2, 6, at: {11, 6, -1})
      |> Smith.fillet(
        radius: 0.1,
        edges: fn edge ->
          send(parent, {:edge, name, edge.length})
          true
        end
      )
    end

    recipe = Smith.box(20, 16, 4) |> Smith.cut(plain ++ [seen.(:a), seen.(:b)] ++ plain)
    assert {:ok, _} = evaluate(trace, recipe, cut_many: 2, cut: 2)
    names = for _ <- 1..24, do: assert_received({:edge, _, _}) |> elem(1)
    assert names == List.duplicate(:a, 12) ++ List.duplicate(:b, 12)
    refute_received {:edge, _, _}
  end

  test "the first step that fails is reported, even if a later tool cannot be built" do
    line = Smith.line({0, 0, 0}, {2, 0, 0})
    rounded = Smith.box(2, 2, 2) |> Smith.fillet(edges: :all, radius: 0.1)
    broken = Smith.box(2, 2, 2) |> Smith.fillet(edges: :all, radius: 9)

    assert {:error, %Error{step: 2, operation: :fuse, reason: :operation_failed}} =
             Smith.box(4, 4, 4) |> Smith.fuse([line, broken, rounded]) |> Smith.evaluate()

    assert {:error,
            %Error{step: 3, operation: :fuse, reason: %Error{step: 2, operation: :fillet}}} =
             Smith.box(4, 4, 4) |> Smith.fuse([rounded, broken, line]) |> Smith.evaluate()
  end

  defp checkpoint_key(recipe) do
    {_, key} =
      recipe.operations |> EvaluationPlan.compile() |> EvaluationPlan.checkpoints() |> List.last()

    assert is_binary(key)
    key
  end

  # Seed real BREP snapshots explicitly. Production only stores a checkpoint
  # if its kernel work takes at least 2 ms, which varies by machine.
  defp prime(recipe) do
    assert {:ok, result} = Smith.evaluate(recipe)
    assert {:ok, brep} = OCEx.to_brep(result.shape)
    snapshot = "plain " <> brep
    key = checkpoint_key(recipe)
    IncrementalCache.put(key, snapshot)
    assert {^key, ^snapshot} = IncrementalCache.fetch([key])
    result
  end

  defp slots(n) do
    for i <- 1..n, do: Smith.box(2, 3, 6, at: {i * 4, 2, -1})
  end

  property "edits reuse the longest unchanged prefix and invalidate its descendants", %{
    trace: trace
  } do
    check all(
            n <- integer(1..5),
            x <- integer(1..10),
            shift <- integer(3..9),
            height <- integer(1..5),
            max_runs: @runs
          ) do
      IncrementalCache.clear()
      tools = slots(n)
      prefix = Smith.cut(Smith.box(24, 16, 4), tools)
      original = prime(prefix)
      boss = Smith.box(3, 3, height, at: {x, 9, 4})
      old = Smith.fuse(prefix, boss)
      complete = prime(old)

      # Same volume, different location. A stale final snapshot must miss.
      moved = Smith.box(3, 3, height, at: {x + shift, 9, 4})
      edited = Smith.fuse(prefix, moved)
      refute checkpoint_key(edited) == checkpoint_key(old)
      assert {:ok, actual} = evaluate(trace, edited, from_brep: 1, cut: 0, cut_many: 0, fuse: 1)

      assert_same_geometry(actual, stepwise(Smith.from_result(original), fuse: moved))

      # Both checkpoints apply. Replaying the boss would give the same shape.
      notch = Smith.box(1, 1, 6, at: {1, 6, -1})
      extended = Smith.cut(old, notch)
      assert {:ok, actual} = evaluate(trace, extended, from_brep: 1, fuse: 0, cut: 1)
      assert_same_geometry(actual, stepwise(Smith.from_result(complete), cut: notch))

      # Identical slots and boss on a wider blank must miss both snapshots.
      wider = Smith.box(24 + shift, 16, 4)
      resized = wider |> Smith.cut(tools) |> Smith.fuse(boss)
      assert {:ok, actual} = evaluate(trace, resized, from_brep: 0, fuse: 1)
      operations = Enum.map(tools, &{:cut, &1}) ++ [fuse: boss]
      assert_same_geometry(actual, stepwise(wider, operations))
    end
  end

  property "a failed group after a cache hit preserves the first nested error", %{
    trace: trace
  } do
    check all(
            n <- integer(1..5),
            good <- integer(0..4),
            bad <- member_of([:cylinder, :box, :sphere]),
            max_runs: @runs
          ) do
      IncrementalCache.clear()
      prefix = Smith.cut(Smith.box(24, 16, 4), slots(n))
      prime(prefix)

      tools = for i <- 1..good//1, do: Smith.box(2, 2, 1, at: {i * 4, 9, 4})

      invalid = [
        cylinder: Smith.cylinder(-1, 2),
        box: Smith.box(-1, 1, 1),
        sphere: Smith.sphere(-1)
      ]

      failures = [invalid[bad] | Keyword.values(Keyword.delete(invalid, bad))]
      recipe = Smith.fuse(prefix, tools ++ failures)
      step = 1 + n + good + 1

      assert {:error,
              %Error{
                step: ^step,
                operation: :fuse,
                reason: %Error{step: 1, operation: ^bad, reason: :invalid_argument}
              }} =
               evaluate(trace, recipe,
                 from_brep: 1,
                 cut: 0,
                 cut_many: 0,
                 fuse: if(good < 3, do: good, else: 0),
                 fuse_many: if(good < 3, do: 0, else: 1)
               )
    end
  end
end
