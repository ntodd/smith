defmodule Smith.EvaluationPropertyTest do
  # Both the snapshot cache and function call counts span processes.
  use ExUnit.Case, async: false
  use ExUnitProperties
  alias Smith.{Error, EvaluationPlan, IncrementalCache}

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  if @runs < 1, do: raise("SMITH_PROPERTY_RUNS must be positive")

  @native [box: 3, cut: 2, cut_many: 2, fuse: 2, fuse_many: 2, from_brep: 1]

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
      tools =
        for {u, v} <- [{x, 5}, {x + offset, 5} | more],
            do: Smith.translate(tool, {u, v, -1})

      # Only two boxes should be built, the blank and one shared tool.
      recipe = apply(Smith, op, [base, tools])
      assert {:ok, actual} = evaluate(trace, recipe, [{batch, 1}, {op, 0}, {:box, 2}])
      assert_same_geometry(actual, stepwise(base, Enum.map(tools, &{op, &1})))
    end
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
    assert {:ok, snapshot} = OCEx.to_brep(result.shape)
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

  property "replaying a failed group after a cache hit preserves the first nested error", %{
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
              }} = evaluate(trace, recipe, from_brep: 1, cut: 0, cut_many: 0, fuse: good)
    end
  end
end
