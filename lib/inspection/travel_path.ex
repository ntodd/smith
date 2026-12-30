defmodule Smith.Inspection.TravelPath do
  @moduledoc false
  alias Smith.Plane
  alias Smith.Assembly.Kinematics
  alias Smith.Inspection.{Clearance, Motion}

  @epsilon Clearance.epsilon()

  def inspect_pair(moving, fixed, motion, opts) do
    with {:ok, box} <- OCEx.Internal.envelope(moving),
         {:ok, target} <- OCEx.Internal.envelope(fixed),
         do: inspect_path(path(moving, box, fixed, target, motion, opts))
  end

  def path(moving, box, fixed, target, motion, opts),
    do: %{moving: moving, fixed: fixed, motion: motion, box: box, target: target, opts: opts}

  def inspect_path(%{motion: motion, opts: opts} = path) do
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

  # Boxes alone can prove that a pair stays apart. Returns the bound, or nil when
  # it takes the real shapes to tell.
  def certify(path), do: certify(path, 0, path.motion.length, 6)

  defp certify(path, a, b, depth) do
    lower = envelope(path, a, b) - @epsilon

    cond do
      lower > @epsilon and lower + path.opts.tolerance >= path.opts.minimum ->
        lower

      depth == 0 ->
        nil

      true ->
        mid = a + (b - a) / 2

        with left when left != nil <- certify(path, a, mid, depth - 1),
             right when right != nil <- certify(path, mid, b, depth - 1),
             do: min(left, right)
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
         {:ok, nearest, volume, bounds} <-
           Clearance.measure(shape, path.fixed, envelope(path, at, at)) do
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

  defp grid(path, last, state) do
    # A step that divides the path evenly must not round up to one more.
    length = path.motion.length * (1 - 1.0e-15)

    # Compare first: a tiny step can make the count too large for a float.
    if length / (path.opts.max_evaluations - 1) > path.opts.step do
      {:ok, %{state | points: [last | state.points], limited: true, unresolved: [{0, last.at}]}}
    else
      count = min(ceil(length / path.opts.step), path.opts.max_evaluations - 1)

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

    accurate = state.best - lower <= speed * path.opts.step + @epsilon
    limit = state.evaluations >= path.opts.max_evaluations or mid <= a.at or mid >= b.at

    if (clear and accurate) or span <= path.opts.step or limit do
      unresolved = if clear, do: state.unresolved, else: merge(state.unresolved, a.at, b.at)

      {:ok,
       %{
         state
         | points: [b | state.points],
           lower: min(state.lower || lower, lower),
           limited:
             state.limited or (limit and not (clear and accurate) and span > path.opts.step),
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
  # between rotated poses: corners can leave the hull of the endpoint boxes. There,
  # take the gap at the middle and what the motion can remove from it on each side.
  defp envelope(%{motion: %{unit: :mm, direction: dir}, box: {lo, hi}, target: {u, v}}, a, b) do
    from = Plane.scale(dir, a)
    to = Plane.scale(dir, b)

    swept = {corner(lo, from, to, &min/2), corner(hi, from, to, &max/2)}
    Clearance.separation(swept, {u, v})
  end

  defp envelope(%{motion: %{relative: relative, speed: speed}} = path, a, b) do
    frame = relative.(a + (b - a) / 2)
    box = path.motion.corners |> Enum.map(&Kinematics.point(frame, &1)) |> Kinematics.box()
    max(0.0, Clearance.separation(box, path.target) - speed * (b - a) / 2)
  end

  defp envelope(_, _, _), do: 0.0

  defp corner({x, y, z}, {ax, ay, az}, {bx, by, bz}, pick),
    do: {x + pick.(ax, bx), y + pick.(ay, by), z + pick.(az, bz)}
end
