defmodule Smith.EvaluationPlan do
  @moduledoc false

  # Operations whose geometry follows from their arguments alone, so it can be stored.
  # Not from_step: its file can change while the path stays the same.
  @pure_operations ~w(box cylinder cone sphere torus edge arc spline bezier polygon
    profile compound translate rotate extrude clean mirror cut fuse common)a
  @reuse_operations @pure_operations ++ [:fillet, :chamfer, :hole, :counterbore, :countersink]

  def checkpoints(groups) do
    if Enum.any?(groups, fn group ->
         Enum.any?(group, fn {{op, _}, _} ->
           op in [
             :cut,
             :fuse,
             :common,
             :fillet,
             :chamfer,
             :hole,
             :counterbore,
             :countersink,
             :compound,
             :profile,
             :extrude
           ]
         end) or length(group) >= 4
       end) do
      fingerprint_checkpoints(groups)
    else
      Enum.map(groups, &{&1, nil})
    end
  end

  defp fingerprint_checkpoints(groups) do
    # Fingerprint the implementation as well as the AST. Hot-loaded evaluator
    # code must not reuse geometry produced by a different implementation.
    version =
      for module <- [
            Smith,
            __MODULE__,
            Smith.Boolean,
            Smith.Features.Hole,
            Smith.Plane,
            Smith.Geometry,
            Smith.Selector,
            OCEx,
            OCEx.Internal,
            OCEx.Native
          ] do
        if Code.ensure_loaded?(module), do: module.module_info(:md5), else: nil
      end

    seed = :crypto.hash(:sha256, :erlang.term_to_binary(version))

    {checkpoints, _} =
      Enum.map_reduce(groups, seed, fn group, digest ->
        next =
          Enum.reduce(group, digest, fn
            _, nil ->
              nil

            {node, _}, previous ->
              if pure?(%Smith.Model{operations: [node]}, @reuse_operations),
                do: :crypto.hash(:sha256, [previous, :erlang.term_to_binary(node)]),
                else: nil
          end)

        {{group, next}, next}
      end)

    # Bound snapshot work for long recipes, not only retained cache memory.
    selected =
      checkpoints
      |> Enum.map(&elem(&1, 1))
      |> Enum.reject(&is_nil/1)
      |> Enum.take(-32)
      |> MapSet.new()

    Enum.map(checkpoints, fn {group, key} ->
      {group, if(MapSet.member?(selected, key), do: key)}
    end)
  end

  def reuse_candidates(recipe) do
    recipe
    |> count_bases(%{})
    |> Enum.filter(fn {_, count} -> count > 1 end)
    # Bound native retention even for very large assemblies. This cap affects
    # reuse only; every recipe still evaluates normally if it is not selected.
    |> Enum.take(128)
    |> MapSet.new(fn {base, _} -> base end)
  end

  def placement_base(%Smith.Model{operations: operations}) do
    {placements, source} =
      Enum.split_while(operations, fn
        {op, args} when op in [:translate, :rotate, :mirror] -> pure?(args)
        _ -> false
      end)

    {%Smith.Model{operations: source}, placements}
  end

  defp count_bases(%Smith.Model{} = model, counts) do
    {base, _} = placement_base(model)

    counts =
      if pure?(base, @reuse_operations), do: Map.update(counts, base, 1, &(&1 + 1)), else: counts

    count_bases(model.operations, counts)
  end

  defp count_bases([head | tail], counts), do: count_bases(tail, count_bases(head, counts))

  defp count_bases(value, counts) when is_tuple(value),
    do: count_bases(Tuple.to_list(value), counts)

  defp count_bases(value, counts) when is_map(value), do: count_bases(Map.values(value), counts)
  defp count_bases(_, counts), do: counts

  def compile(operations) do
    operations
    |> Enum.reverse()
    |> Enum.with_index(1)
    |> group()
  end

  def group(nodes) do
    nodes
    |> Enum.chunk_by(fn
      {{operation, args}, index} when operation in [:translate, :rotate, :mirror] ->
        if pure?(args), do: :transforms, else: {:barrier, index}

      {{operation, [%Smith.Model{} = tool]}, index} when operation in [:cut, :fuse] ->
        if callback?(tool), do: {:barrier, index}, else: operation

      {{operation, opts}, index} when operation in [:hole, :counterbore, :countersink] ->
        if is_list(opts) and Keyword.keyword?(opts) and match?(%Smith.Plane{}, opts[:on]) and
             pure?(opts),
           do: :independent_holes,
           else: {:barrier, index}

      {_, index} ->
        {:barrier, index}
    end)
    # Two-tool groups cost more on the measured clip than sequential cuts.
    # Reserve native batching for longer runs where repeated cleanup dominates.
    |> Enum.flat_map(fn
      [{{op, _}, _}, _] = group when op in [:translate, :rotate, :mirror] -> [group]
      [first, second] -> [[first], [second]]
      group -> [group]
    end)
  end

  # Intersections between the tools of a native batch cost more than the batch saves
  # once several tools share a place. One overlap each still pays off.
  def crowded?(box, run), do: crowded?(box, run, 0)

  defp crowded?(_, _, 2), do: true
  defp crowded?(_, [], _), do: false

  defp crowded?(box, [{_, _, other} | run], count),
    do: crowded?(box, run, if(overlap?(box, other), do: count + 1, else: count))

  defp overlap?({{x0, y0, z0}, {x1, y1, z1}}, {{u0, v0, w0}, {u1, v1, w1}}) do
    overlap?(x0, x1, u0, u1) and overlap?(y0, y1, v0, v1) and overlap?(z0, z1, w0, w1)
  end

  # Boxes that only touch are clear of each other. A flat tool has next to no thickness,
  # so what counts as touching depends on the thinner box.
  defp overlap?(a0, a1, b0, b1),
    do: min(a1, b1) - max(a0, b0) > min(1.0e-5, min(a1 - a0, b1 - b0) / 2)

  # The tools of a group are built before the operations on them run. Only the caller's
  # own functions could tell.
  defp callback?(value) when is_function(value), do: true
  defp callback?([head | tail]), do: callback?(head) or callback?(tail)
  defp callback?(value) when is_tuple(value), do: value |> Tuple.to_list() |> callback?()
  defp callback?(value) when is_map(value), do: value |> Map.to_list() |> callback?()
  defp callback?(_), do: false

  defp pure?(value), do: pure?(value, @pure_operations)

  defp pure?(%Smith.Model{operations: operations}, allowed) when is_list(operations) do
    operations != [] and
      Enum.all?(operations, fn
        {operation, args} -> operation in allowed and pure?(args, allowed)
        _ -> false
      end)
  end

  defp pure?(%Smith.Model{}, _), do: false
  defp pure?([], _), do: true
  defp pure?([head | tail], allowed), do: pure?(head, allowed) and pure?(tail, allowed)
  defp pure?(value, allowed) when is_tuple(value), do: pure?(Tuple.to_list(value), allowed)
  defp pure?(value, allowed) when is_map(value), do: pure?(Map.to_list(value), allowed)
  defp pure?(value, _), do: is_number(value) or is_atom(value) or is_binary(value)
end
