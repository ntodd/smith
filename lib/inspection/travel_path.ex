defmodule Smith.Inspection.TravelPath do
  @moduledoc false
  alias Smith.Plane
  alias Smith.Inspection.Motion

  # OCCT's linear confusion, independent of the design allowance and the path step.
  @epsilon 1.0e-7

  def inspect_pair(moving, fixed, motion, opts) do
    with {:ok, box} <- OCEx.Internal.envelope(moving),
         {:ok, target} <- OCEx.Internal.envelope(fixed) do
      path = %{
        moving: moving,
        fixed: fixed,
        motion: motion,
        box: box,
        target: target,
        opts: opts
      }

      with {:ok, a} <- sample(path, 0) do
        state = %{
          points: [a],
          evaluations: 1,
          best: a.measured,
          lower: nil,
          unresolved: [],
          possible_contact: nil,
          limited: false
        }

        if opts.max_evaluations == 1 do
          {:ok, %{state | limited: true, unresolved: [{0, motion.length}]}}
        else
          with {:ok, b} <- sample(path, motion.length) do
            state = %{state | evaluations: 2, best: min(a.measured, b.measured)}

            case opts.method do
              :sampled -> grid(path, b, state)
              :adaptive -> refine(path, a, b, state)
            end
          end
        end
      end
    end
  end

  def validate(shape) do
    case OCEx.shape_type(shape) do
      {:ok, :solid} -> :ok
      {:ok, kind} when kind in [:compound, :compsolid] -> validate_compound(shape)
      {:ok, _} -> {:error, :wrong_shape_type}
      error -> error
    end
  end

  # Loose faces, edges or vertices affect distance but have no material volume.
  defp validate_compound(shape) do
    with {:ok, [_ | _] = solids} <- OCEx.solids(shape),
         :ok <- validate_members(shape, solids, &OCEx.faces/1),
         :ok <- validate_members(shape, solids, &OCEx.edges/1) do
      validate_members(shape, solids, &OCEx.vertices/1)
    else
      {:ok, []} -> {:error, :wrong_shape_type}
      error -> error
    end
  end

  # OCEx traverses in topology order, emitting a shared subshape only on its
  # first visit. Match that sequence against the solids without copying them:
  # visiting each solid separately can repeat shared faces, edges and vertices.
  defp validate_members(shape, solids, members) do
    with {:ok, all} <- members.(shape) do
      match_solids(all, solids, members)
    end
  end

  defp match_solids([], _, _), do: :ok
  defp match_solids(_, [], _), do: {:error, :wrong_shape_type}

  defp match_solids(all, [solid | rest], members) do
    with {:ok, parts} <- members.(solid),
         {:ok, remaining} <- match_members(all, parts) do
      match_solids(remaining, rest, members)
    end
  end

  defp match_members([], _), do: {:ok, []}
  defp match_members(all, []), do: {:ok, all}

  defp match_members([next | rest] = all, [part | parts]) do
    with {:ok, same} <- OCEx.same?(next, part) do
      match_members(if(same, do: rest, else: all), parts)
    end
  end

  defp sample(path, at) do
    with {:ok, shape} <- Motion.place(path.moving, path.motion, at),
         {:ok, nearest, volume, bounds} <- measure(shape, path.fixed, envelope(path, at, at)) do
      d = nearest.distance
      interference = volume > path.opts.volume_tolerance

      {:ok,
       %{
         at: at,
         measured: d,
         point_a: nearest.point_a,
         point_b: nearest.point_b,
         interference_mm3: volume,
         bounds: bounds,
         contact: d <= @epsilon,
         interference: interference,
         violation: d + path.opts.tolerance < path.opts.minimum or interference
       }}
    end
  end

  defp measure(a, b, gap) when gap > @epsilon do
    with {:ok, nearest} <- OCEx.closest_points(a, b), do: {:ok, nearest, 0.0, nil}
  end

  # Compound boundary distance can miss containment. A common vertex is
  # a material witness on both bodies, even with no boundary crossing.
  defp measure(a, b, _) do
    with {:ok, common} <- OCEx.common(a, b), {:ok, volume} <- OCEx.volume(common) do
      if volume > 0 do
        with {:ok, bounds} <- OCEx.bounds(common),
             {:ok, [vertex | _]} <- OCEx.vertices(common),
             {:ok, point} <- OCEx.point(vertex) do
          {:ok, %{distance: 0.0, point_a: point, point_b: point}, volume, bounds}
        else
          {:ok, []} -> {:error, :empty_shape}
          error -> error
        end
      else
        with {:ok, nearest} <- OCEx.closest_points(a, b), do: {:ok, nearest, 0.0, nil}
      end
    end
  end

  defp grid(path, last, state) do
    count = ceil(path.motion.length / path.opts.resolution)

    if count + 1 > path.opts.max_evaluations do
      {:ok, %{state | points: [last | state.points], limited: true, unresolved: [{0, last.at}]}}
    else
      Enum.reduce_while(1..(count - 1)//1, {:ok, state}, fn i, {:ok, acc} ->
        case sample(path, last.at * i / count) do
          {:ok, point} ->
            {:cont,
             {:ok, %{acc | evaluations: acc.evaluations + 1, points: [point | acc.points]}}}

          error ->
            {:halt, error}
        end
      end)
      |> case do
        {:ok, acc} -> {:ok, %{acc | points: [last | acc.points]}}
        error -> error
      end
    end
  end

  # Material distance is Lipschitz in the moving solid's maximum displacement.
  # Add the two endpoint inequalities to bound every point between them.
  defp refine(path, a, b, state) do
    span = b.at - a.at
    mid = a.at + span / 2
    speed = path.motion.speed
    gap = (a.measured + b.measured - speed * span) / 2
    lower = max(0.0, max(gap, envelope(path, a.at, b.at)) - @epsilon)

    separate = not a.contact and not b.contact and lower > @epsilon

    clear =
      separate and not a.violation and not b.violation and
        lower + path.opts.tolerance >= path.opts.minimum

    accurate = state.best - lower <= speed * path.opts.resolution + @epsilon
    limit = state.evaluations >= path.opts.max_evaluations or mid <= a.at or mid >= b.at

    if (clear and accurate) or span <= path.opts.resolution or limit do
      unresolved = if clear, do: state.unresolved, else: merge(state.unresolved, a.at, b.at)

      {:ok,
       %{
         state
         | points: [b | state.points],
           lower: min(state.lower || lower, lower),
           limited:
             state.limited or (limit and not (clear and accurate) and span > path.opts.resolution),
           possible_contact: state.possible_contact || if(not separate, do: a.at),
           unresolved: unresolved
       }}
    else
      with {:ok, m} <- sample(path, mid),
           next = %{state | best: min(state.best, m.measured), evaluations: state.evaluations + 1},
           {:ok, left} <- refine(path, a, m, next),
           do: refine(path, m, b, left)
    end
  end

  defp merge([{start, a} | tail], a, b), do: [{start, b} | tail]
  defp merge(intervals, a, b), do: [{a, b} | intervals]

  # The swept box is often tight along straight guide rails. It cannot be used
  # between rotated poses: corners can leave the hull of the endpoint boxes.
  defp envelope(%{motion: %{unit: :mm, direction: dir}, box: {lo, hi}, target: {u, v}}, a, b) do
    from = Plane.scale(dir, a)
    to = Plane.scale(dir, b)

    Enum.reduce(0..2, 0.0, fn i, sum ->
      low = elem(lo, i) + min(elem(from, i), elem(to, i))
      high = elem(hi, i) + max(elem(from, i), elem(to, i))
      d = max(0, max(low - elem(v, i), elem(u, i) - high))
      sum + d * d
    end)
    |> :math.sqrt()
  end

  defp envelope(_, _, _), do: 0.0
end
