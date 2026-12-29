defmodule Smith.Inspection.Thickness do
  @moduledoc false
  alias Smith.{Geometry, Measure}
  alias Smith.Inspection.RayTree
  import Smith.Plane, only: [add: 2, sub: 2, dot: 2, scale: 2]

  @axes [{1, 0, 0}, {0, 1, 0}, {0, 0, 1}]
  @epsilon 1.0e-7
  @limit 100_000
  @mode_keys [:mode, :direction, :normal]
  @area_keys [:within, :minimum, :resolution, :tolerance, :max_samples | @mode_keys]

  def at(source, opts) do
    with true <- Geometry.options(opts, [:point | @mode_keys]) and point?(opts[:point]),
         {:ok, mode} <- mode(opts),
         {:ok, result} <- Geometry.result(source) do
      point = opts[:point]
      solid = containing_solid(result.shape, point)
      target = prepare(solid, mode)
      direction = mode.direction || nearest_normal(target, point, mode)

      case chord(target, point, direction) do
        nil ->
          {:error, :grazing_probe}

        span ->
          span =
            if mode.direction == nil and distance(point, span.b) < distance(point, span.a),
              do: reverse(span),
              else: span

          {:ok,
           %Measure{
             kind: :thickness,
             unit: :mm,
             points: [span.a, span.b],
             value: span.length,
             source_revision: result.revision
           }}
      end
    else
      false -> {:error, :invalid_options}
      error -> error
    end
  rescue
    ArithmeticError -> {:error, :numerical_failure}
  catch
    {:thickness, reason} -> {:error, reason}
  end

  def inspect_source(source, opts) do
    with true <- Geometry.options(opts, @area_keys),
         {:ok, mode} <- mode(opts),
         resolution = Keyword.get(opts, :resolution, 0.5),
         tolerance = Keyword.get(opts, :tolerance, 1.0e-6),
         limit = Keyword.get(opts, :max_samples, @limit),
         true <-
           positive?(resolution) and positive?(opts[:minimum]) and finite?(tolerance) and
             tolerance >= 0,
         true <- limit in 1..@limit,
         true <- not Keyword.has_key?(opts, :within) or bounds?(opts[:within]),
         {:ok, result} <- Geometry.result(source),
         {:ok, bounds} <- OCEx.bounds(result.shape) do
      region = Keyword.get(opts, :within, bounds)

      sampling = %{
        method: :native_line_grid,
        resolution_mm: resolution,
        max_samples: limit,
        samples: 0,
        scan_lines: 0,
        refined_lines: 0,
        excluded_samples: 0
      }

      initial = %{best: nil, sampling: sampling, errors: []}

      summary =
        result.shape
        |> solids()
        |> Enum.with_index()
        |> Enum.reduce_while(initial, fn {shape, index}, acc ->
          scan(shape, index, region, mode, acc)
        end)

      errors =
        if summary.errors == [] and summary.best == nil,
          do: [%{reason: :no_samples}],
          else: Enum.reverse(summary.errors)

      best = summary.best || %{length: nil, a: nil, b: nil, solid_index: nil}

      measured_status =
        cond do
          is_nil(best.length) -> nil
          best.length < opts[:minimum] - tolerance -> :failed
          true -> :passed
        end

      {:ok,
       Map.merge(mode, %{
         kind: :thickness,
         status: if(errors == [], do: measured_status, else: :error),
         measurement_status: measured_status,
         source_revision: result.revision,
         expected: opts[:minimum],
         tolerance: tolerance,
         unit: :mm,
         measured: best.length,
         point_a: best.a,
         point_b: best.b,
         solid_index: best.solid_index,
         within: region,
         analysis: :sampled,
         sampling: summary.sampling,
         errors: errors
       })}
    else
      false -> {:error, :invalid_options}
      error -> error
    end
  rescue
    ArithmeticError -> {:error, :numerical_failure}
  catch
    {:thickness, reason} -> {:error, reason}
  end

  defp mode(opts) do
    direction? = Keyword.has_key?(opts, :direction)
    normal? = Keyword.has_key?(opts, :normal)
    default = if direction?, do: :directional, else: :normal

    case {Keyword.get(opts, :mode, default), direction?, normal?} do
      {:directional, true, false} ->
        with {:ok, d} <- Geometry.unit(opts[:direction]),
             do: {:ok, %{mode: :directional, direction: d, normal: nil}}

      {:section, false, true} ->
        with {:ok, n} <- Geometry.unit(opts[:normal]),
             do: {:ok, %{mode: :section, direction: nil, normal: n}}

      {:normal, false, false} ->
        {:ok, %{mode: :normal, direction: nil, normal: nil}}

      _ ->
        {:error, :invalid_options}
    end
  end

  defp finite?(n), do: is_number(n) and abs(n) <= 1.7976931348623157e308
  defp positive?(n), do: finite?(n) and n > 0
  defp point?({x, y, z}), do: finite?(x) and finite?(y) and finite?(z)
  defp point?(_), do: false

  defp bounds?({a, b}),
    do: point?(a) and point?(b) and Enum.all?(0..2, &(elem(a, &1) < elem(b, &1)))

  defp bounds?(_), do: false

  defp solids(shape) do
    case unwrap(OCEx.solids(shape)) do
      [] -> fail(:wrong_shape_type)
      solids -> solids
    end
  end

  defp containing_solid(shape, point) do
    case Enum.filter(
           solids(shape),
           &(inside?(point, unwrap(OCEx.bounds(&1))) and separation(&1, point) <= @epsilon)
         ) do
      [] -> fail(:point_outside_material)
      [solid] -> solid
      _ -> fail(:ambiguous_probe)
    end
  end

  defp prepare(shape, mode) do
    {lo, hi} = bounds = unwrap(OCEx.bounds(shape))

    faces =
      if mode.direction == nil do
        for face <- unwrap(OCEx.faces(shape)) do
          %{shape: face, info: unwrap(OCEx.face_info(face)), bounds: unwrap(OCEx.bounds(face))}
        end
      end

    %{
      shape: shape,
      bounds: bounds,
      reach: distance(lo, hi) + 1,
      faces: faces,
      shells: unwrap(OCEx.shells(shape))
    }
  end

  defp nearest_normal(target, point, mode) do
    candidates = Enum.map(target.faces, &{separation(&1.shape, point), &1})

    {_, direction} =
      candidates
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce_while({nil, nil}, fn {d, face}, {nearest, direction} = acc ->
        if nearest != nil and d > nearest + @epsilon do
          {:halt, acc}
        else
          v = project(normal(target, face, point, d), mode.normal)

          cond do
            v == nil -> {:cont, acc}
            direction == nil -> {:cont, {d, v}}
            parallel?(direction, v) -> {:cont, acc}
            true -> fail(:ambiguous_normal)
          end
        end
      end)

    direction || fail(:no_section_normal)
  end

  defp normal(_, %{info: %{type: :plane, normal: n}}, _, _), do: n

  defp normal(_, %{info: %{type: :cylinder} = info}, point, _) do
    radial = project(sub(point, info.axis_origin), info.axis_direction)
    radial || fail(:ambiguous_normal)
  end

  # Unsigned distance has a cusp on a curved face. A column of the Hessian
  # of half the squared distance there is n_i * n, even on a cavity wall.
  defp normal(_, %{shape: face}, point, d) when d <= @epsilon do
    h = 1.0e-4
    steps = Enum.map(@axes, &scale(&1, h))
    pivot = Enum.max_by(steps, &separation(face, add(point, &1)))

    square = fn delta ->
      a = separation(face, add(point, delta))
      b = separation(face, sub(point, delta))
      a * a + b * b
    end

    column =
      for step <- steps do
        (square.(add(pivot, step)) - square.(sub(pivot, step))) / (8 * h * h)
      end
      |> List.to_tuple()

    if dot(column, column) < 0.25, do: fail(:ambiguous_normal)
    unwrap(Geometry.unit(column))
  end

  defp normal(_, %{shape: face}, point, d) do
    h = min(1.0e-4, d / 3)

    gradient =
      for axis <- @axes do
        difference(face, point, scale(axis, h)) / (2 * h)
      end
      |> List.to_tuple()

    if dot(gradient, gradient) < 0.99, do: fail(:ambiguous_normal)
    unwrap(Geometry.unit(gradient))
  end

  defp difference(shape, point, step),
    do: separation(shape, add(point, step)) - separation(shape, sub(point, step))

  defp project(v, nil), do: v

  defp project(v, axis) do
    projected = sub(v, scale(axis, dot(axis, v)))
    if dot(projected, projected) > 1.0e-16, do: unwrap(Geometry.unit(projected))
  end

  defp chord(target, point, direction) do
    hits =
      for span <- spans(target, line(target, point, direction), direction),
          dot(sub(span.a, point), direction) <= @epsilon,
          dot(sub(span.b, point), direction) >= -@epsilon,
          do: span

    case hits do
      [span] ->
        if interior?(target, span) and
             (distance(point, span.a) <= @epsilon or distance(point, span.b) <= @epsilon or
                not boundary?(target, point)) do
          span
        end

      _ ->
        nil
    end
  end

  defp line(target, point, direction) do
    offset = scale(direction, target.reach)
    unwrap(OCEx.edge(sub(point, offset), add(point, offset)))
  end

  defp spans(target, lines, direction) do
    cut = unwrap(OCEx.common(target.shape, lines))

    for edge <- unwrap(OCEx.edges(cut)),
        info = unwrap(OCEx.edge_info(edge)),
        info.length > @epsilon do
      span = %{a: info.start, b: info.end, length: info.length}
      if dot(sub(span.b, span.a), direction) > 0, do: span, else: reverse(span)
    end
  end

  defp reverse(span), do: %{span | a: span.b, b: span.a}
  defp interior?(target, span), do: not boundary?(target, midpoint(span.a, span.b))

  defp boundary?(target, point),
    do: Enum.any?(target.shells, &(separation(&1, point) <= @epsilon))

  defp scan(shape, index, region, mode, acc) do
    {target, local} =
      with_evidence(acc, fn ->
        target = prepare(shape, mode)
        {target, regions(target, region)}
      end)

    directions = if mode.direction, do: [mode.direction], else: @axes

    result =
      Enum.reduce(local, acc, fn patch, state ->
        next = reduce_samples(directions, state, &grid(target, &1, patch, mode, index, &2))

        if next.sampling.samples == state.sampling.samples,
          do: error(next, index, :no_samples),
          else: next
      end)

    {:cont, result}
  catch
    {:scan_error, state, reason} -> {:halt, error(state, index, reason)}
  end

  # Attach the innermost completed state before unwinding the nested scans.
  defp reduce_samples(items, acc, fun) do
    Enum.reduce(items, acc, fn item, state ->
      with_evidence(state, fn -> fun.(item, state) end)
    end)
  end

  defp with_evidence(state, fun) do
    fun.()
  rescue
    ArithmeticError -> throw({:scan_error, state, :numerical_failure})
  catch
    {:thickness, reason} -> throw({:scan_error, state, reason})
  end

  # Every line is intersected with the original, unclipped solid. A span's
  # overlap with the window belongs to one connected patch, but the bounds
  # of several patches may overlap. Only then do we need a membership test.
  defp regions(%{bounds: {a, b}} = target, {lo, hi} = region) do
    low = zip(a, lo, &max/2)
    high = zip(b, hi, &min/2)

    cond do
      not bounds?({low, high}) ->
        []

      inside?(a, region) and inside?(b, region) ->
        [{target.bounds, nil}]

      true ->
        {x, y, z} = sub(high, low)
        box = unwrap(OCEx.translate(unwrap(OCEx.box(x, y, z)), low))
        common = unwrap(OCEx.common(target.shape, box))

        case unwrap(OCEx.solids(common)) do
          [patch] -> [{unwrap(OCEx.bounds(patch)), nil}]
          patches -> for patch <- patches, do: {unwrap(OCEx.bounds(patch)), patch}
        end
    end
  end

  defp grid(target, axis, {{lo, hi} = box, patch}, mode, index, acc) do
    seed = Enum.min_by(@axes, &abs(dot(&1, axis)))
    u = unwrap(Geometry.unit(RayTree.cross(seed, axis)))
    v = RayTree.cross(axis, u)
    center = midpoint(lo, hi)
    extent = sub(hi, lo)
    {nx, dx} = steps(extent, u, acc.sampling)
    {ny, dy} = steps(extent, v, acc.sampling)
    count = nx * ny
    check_limit(acc.sampling, count)

    # Parallel line batches amortize native boolean setup without splitting
    # the measurement edges at intersections with other grid directions.
    0..(count - 1)
    |> Stream.chunk_every(128)
    |> reduce_samples(acc, fn indices, state ->
      # Earlier refinements can consume budget between batches.
      batch_size = length(indices)
      check_limit(state.sampling, batch_size)

      lines =
        for i <- indices do
          x = (rem(i, nx) - (nx - 1) / 2) * dx
          y = (div(i, nx) - (ny - 1) / 2) * dy
          line(target, add(center, add(scale(u, x), scale(v, y))), axis)
        end

      batch = unwrap(OCEx.compound(lines))
      intervals = spans(target, batch, axis)
      state = update_in(state.sampling.scan_lines, &(&1 + batch_size))

      reduce_samples(intervals, state, fn span, current ->
        anchor = overlap(span, box, axis)

        cond do
          anchor == nil -> current
          patch != nil and separation(patch, anchor) > @epsilon -> current
          not interior?(target, span) -> exclude(current)
          mode.direction != nil -> accept(current, span, index)
          true -> surface_samples(target, span, anchor, box, axis, mode, index, current)
        end
      end)
    end)
  end

  defp steps(extent, {x, y, z}, sampling) do
    width = dot(extent, {abs(x), abs(y), abs(z)})
    if width / sampling.max_samples > sampling.resolution_mm, do: fail(:sample_limit)
    n = max(1, ceil(width / sampling.resolution_mm))
    {n, width / n}
  end

  # Restrict the probe location, never the length of its material interval.
  defp overlap(span, {lo, hi}, axis) do
    {start, finish} =
      Enum.reduce(0..2, {0.0, span.length}, fn i, {a, b} ->
        origin = elem(span.a, i)
        d = elem(axis, i)
        low = elem(lo, i) - origin
        high = elem(hi, i) - origin

        cond do
          abs(d) > 1.0e-14 -> {max(a, min(low / d, high / d)), min(b, max(low / d, high / d))}
          low > @epsilon or high < -@epsilon -> {1.0, 0.0}
          true -> {a, b}
        end
      end)

    if finish - start > @epsilon, do: add(span.a, scale(axis, (start + finish) / 2))
  end

  defp surface_samples(target, span, anchor, box, axis, mode, index, acc) do
    # Assign each surface to its least oblique grid. A line already normal
    # to both walls is one measurement, not two independent samples.
    {result, _} =
      for p <- [span.a, span.b],
          origin = if(inside?(p, box), do: p, else: anchor),
          face <- target.faces,
          inside?(p, face.bounds),
          reduce: {acc, false} do
        {state, counted} = current ->
          with_evidence(state, fn ->
            direction = surface_direction(target, face, p, origin, axis, mode)

            cond do
              direction == nil ->
                current

              not aligned?(axis, direction) ->
                {refine(target, origin, direction, index, state), counted}

              counted ->
                current

              true ->
                {accept(state, if(p == span.a, do: span, else: reverse(span)), index), true}
            end
          end)
      end

    result
  end

  defp surface_direction(target, face, p, origin, axis, mode) do
    with true <- separation(face.shape, p) <= @epsilon,
         n = normal(target, face, p, 0),
         ^axis <- Enum.max_by(@axes, &abs(dot(&1, n))),
         projected when not is_nil(projected) <- project(n, mode.normal) do
      if origin == p or face.info.type == :plane or aligned?(axis, projected) do
        projected
      else
        project(normal(target, face, origin, separation(face.shape, origin)), mode.normal)
      end
    else
      _ -> nil
    end
  end

  # Even a small transverse component can change which face the line exits.
  defp aligned?(axis, direction), do: RayTree.cross(axis, direction) == {0, 0, 0}

  defp refine(target, origin, direction, index, state) do
    sampling = state.sampling
    check_limit(sampling, 1)
    next = %{state | sampling: %{sampling | refined_lines: sampling.refined_lines + 1}}

    case chord(target, origin, direction) do
      nil -> exclude(next)
      measured -> accept(next, measured, index)
    end
  end

  defp check_limit(sampling, extra) do
    if sampling.scan_lines + sampling.refined_lines + extra > sampling.max_samples,
      do: fail(:sample_limit)
  end

  defp accept(acc, span, index) do
    stats = acc.sampling
    if stats.samples >= stats.max_samples, do: throw({:scan_error, acc, :sample_limit})

    best =
      if acc.best == nil or span.length < acc.best.length,
        do: Map.put(span, :solid_index, index),
        else: acc.best

    %{acc | best: best, sampling: %{stats | samples: stats.samples + 1}}
  end

  defp exclude(acc), do: update_in(acc.sampling.excluded_samples, &(&1 + 1))

  defp error(acc, index, reason),
    do: %{acc | errors: [%{reason: reason, solid_index: index} | acc.errors]}

  defp inside?(p, {a, b}),
    do:
      Enum.all?(
        0..2,
        &(elem(p, &1) >= elem(a, &1) - @epsilon and elem(p, &1) <= elem(b, &1) + @epsilon)
      )

  defp zip({a, b, c}, {x, y, z}, fun), do: {fun.(a, x), fun.(b, y), fun.(c, z)}
  defp midpoint(a, b), do: add(a, scale(sub(b, a), 0.5))
  defp parallel?(a, b), do: abs(dot(a, b)) >= 1 - 1.0e-12
  defp distance(a, b), do: Geometry.norm(sub(a, b))
  defp separation(shape, p), do: unwrap(OCEx.distance_to_point(shape, p))
  defp unwrap({:ok, value}), do: value
  defp unwrap({:error, reason}), do: fail(reason)
  defp fail(reason), do: throw({:thickness, reason})
end
