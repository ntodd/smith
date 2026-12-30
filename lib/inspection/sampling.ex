defmodule Smith.Inspection.Sampling do
  @moduledoc false
  alias Smith.{Geometry, Mesh, Options}
  alias Smith.Inspection.{Corners, RayTree, Scope}
  import Smith.Plane, only: [add: 2, sub: 2, dot: 2, scale: 2]

  @max_samples 100_000
  @angular 0.2
  # Include the nominal 45° boundary despite roundoff in normalized vectors.
  @opposed -:math.cos(:math.pi() / 4) + 1.0e-12
  @cap :math.sin(5 * :math.pi() / 180)

  # Elixir integers can exceed the range of the double-precision mesh arithmetic.
  defp amount?(n), do: Options.nonnegative?(n)

  def measure(result, kind, opts, scope \\ nil) do
    with {:ok, config} <- options(kind, opts),
         {:ok, solids} <- targets(result, kind, scope) do
      config = Map.put(config, :scope, scope)

      sampling = %{
        deflection_mm: config.deflection,
        angular_deflection_rad: @angular,
        subdivisions: config.subdivisions,
        triangles: 0,
        samples: 0,
        corner_samples: 0,
        excluded_samples: 0,
        refined_samples: 0,
        max_edge_mm: 0
      }

      initial = %{
        best: nil,
        excluded: nil,
        corner: nil,
        sampling: sampling,
        errors: [],
        observed: %{}
      }

      summary = Enum.reduce_while(solids, initial, &inspect_solid(&1, &2, config))

      details = %{
        sampling: summary.sampling,
        source_revision: result.revision,
        errors: Enum.reverse(summary.errors),
        shortest_excluded: summary.excluded,
        shortest_corner: summary.corner
      }

      details = if scope, do: Map.put(details, :observed, summary.observed), else: details
      {:ok, config.metadata |> Map.merge(details) |> Map.merge(summary.best || %{measured: nil})}
    end
  end

  # Keep the other solids' findings if one cannot be measured. Only the shared
  # work limit or an arithmetic failure stops further traversal.
  defp inspect_solid({shape, info}, acc, config) do
    stats = acc.sampling
    n = stats.subdivisions
    remaining = @max_samples - stats.triangles * n * n - stats.refined_samples

    scope = if config.scope, do: %{config.scope | feature: info[:feature]}

    with {:ok, raw} <- OCEx.mesh(shape, config.deflection, @angular),
         true <- length(raw.triangles) * n * n <= remaining,
         {:ok, triangles} <- facets(raw),
         {:ok, triangles} <- Scope.tag(scope, shape, raw, triangles) do
      count = length(triangles)
      local = sample(triangles, %{config | scope: scope}, remaining - count * n * n)
      max_edge = Enum.max_by(triangles, & &1.edge).edge / n

      next = %{
        stats
        | triangles: stats.triangles + count,
          samples: stats.samples + local.samples,
          corner_samples: stats.corner_samples + local.corner_samples,
          excluded_samples: stats.excluded_samples + local.excluded_samples,
          refined_samples: stats.refined_samples + local.refined_samples,
          max_edge_mm: max(stats.max_edge_mm, max_edge)
      }

      result = %{
        acc
        | best: worst(acc.best, identify(local.best, info), config.kind),
          excluded: worst(acc.excluded, identify(local.excluded, info), :excluded),
          corner: worst(acc.corner, identify(local.corner, info), :width),
          observed:
            Enum.reduce(local.observed, acc.observed, fn {name, witness}, all ->
              record(all, name, identify(witness, info), config.kind, witness.samples)
            end),
          sampling: next
      }

      cond do
        local.missing -> {:cont, error(result, info, :missing_intersection)}
        no_samples?(local, scope) -> {:cont, error(result, info, :no_samples)}
        true -> {:cont, result}
      end
    else
      false -> {:halt, error(acc, info, :sample_limit)}
      {:error, reason} -> {:cont, error(acc, info, reason)}
    end
  rescue
    ArithmeticError -> {:halt, error(acc, info, :numerical_failure)}
  catch
    :sample_limit -> {:halt, error(acc, info, :sample_limit)}
    {:scope_error, reason} -> {:halt, error(acc, info, reason)}
  end

  # A solid outside an inclusion, or wholly covered by an exception, need
  # not contribute to the main rule. An inconclusive selected ray still does.
  defp no_samples?(%{best: best}, _) when not is_nil(best), do: false
  defp no_samples?(_, nil), do: true

  defp no_samples?(local, scope) do
    local.excluded_samples > 0 or local.corner_samples > 0 or
      ((scope.mode == :except or not is_nil(scope.feature)) and map_size(local.observed) == 0)
  end

  defp identify(nil, _), do: nil
  defp identify(witness, info), do: Map.merge(witness, info)

  defp error(acc, info, reason),
    do: %{acc | errors: [Map.put(info, :reason, reason) | acc.errors]}

  defp options(kind, opts) do
    width = [minimum: &(amount?(&1) and &1 > 0), subdivisions: &(&1 in 1..16)]

    {rules, required} =
      case kind do
        :wall_thickness ->
          {width, [:minimum]}

        :feature_width ->
          {[{:normal, &direction?/1} | width], [:minimum, :normal]}

        :overhang ->
          {[
             maximum: &(Options.number?(&1) and &1 >= 0 and &1 <= 90),
             build_direction: &direction?/1,
             reference_point: &Geometry.point?/1,
             contact_tolerance: &amount?/1
           ], [:maximum, :build_direction]}
      end

    rules = rules ++ [tolerance: &amount?/1, deflection: &(amount?(&1) and &1 >= 0.001)]

    with :ok <- Options.check(opts, rules, required ++ [:tolerance]),
         {:ok, metadata} <- settings(kind, opts) do
      {:ok,
       %{
         kind: kind,
         deflection: Keyword.get(opts, :deflection, 0.05),
         subdivisions: Keyword.get(opts, :subdivisions, 1),
         metadata: metadata
       }}
    end
  end

  defp settings(:overhang, opts) do
    # The bed contact needs both its position and how close counts as touching.
    case {Keyword.has_key?(opts, :reference_point), Keyword.has_key?(opts, :contact_tolerance)} do
      {true, false} ->
        Options.missing(:contact_tolerance)

      {false, true} ->
        Options.missing(:reference_point)

      _ ->
        {:ok,
         %{
           unit: :degrees,
           build_direction: direction(opts[:build_direction]),
           reference_point: opts[:reference_point],
           contact_tolerance: opts[:contact_tolerance]
         }}
    end
  end

  defp settings(:feature_width, opts),
    do: {:ok, %{unit: :mm, normal: direction(opts[:normal])}}

  defp settings(:wall_thickness, _), do: {:ok, %{unit: :mm}}

  defp direction?(v), do: Geometry.point?(v) and norm(v) > 1.0e-12
  defp direction(v), do: scale(v, 1 / norm(v))

  # An inlay can disappear in the union, so check each region's own solids.
  defp targets(%Smith.Part.Result{regions: regions}, :feature_width, scope) do
    with {:ok, groups} <-
           Geometry.collect(regions, fn region ->
             solids(
               region.result.shape,
               %{
                 region: region.name,
                 region_revision: region.result.revision
               },
               scope
             )
           end),
         do: {:ok, List.flatten(groups)}
  end

  defp targets(result, _, scope), do: solids(result.shape, %{}, scope)

  defp solids(shape, info, nil), do: solids(shape, info)

  defp solids(shape, info, scope) do
    with {:ok, parts} <- Scope.partition(scope, shape, info),
         {:ok, groups} <- Geometry.collect(parts, fn {part, hints} -> solids(part, hints) end),
         do: {:ok, List.flatten(groups)}
  end

  defp solids(shape, metadata) do
    case OCEx.solids(shape) do
      {:ok, []} ->
        {:error, :wrong_shape_type}

      {:ok, items} ->
        {:ok,
         Enum.with_index(items, fn item, i -> {item, Map.put(metadata, :solid_index, i)} end)}

      error ->
        error
    end
  end

  defp facets(raw) do
    mesh = Mesh.weld(raw)

    case Mesh.inspect(mesh) do
      %{watertight: true, winding_consistent: true, volume: v} when v > 0 ->
        points = List.to_tuple(mesh.vertices)

        Geometry.collect(mesh.triangles, fn {i, j, k} ->
          triangle(elem(points, i), elem(points, j), elem(points, k))
        end)

      _ ->
        {:error, :invalid_mesh}
    end
  end

  defp triangle(a, b, c) do
    ab = sub(b, a)
    ac = sub(c, a)
    normal = RayTree.cross(ab, ac)
    area2 = norm(normal)

    if area2 > 0 do
      edge = max(norm(ab), max(norm(ac), norm(sub(c, b))))
      center = add(a, scale(add(ab, ac), 1 / 3))

      {:ok,
       %{
         a: a,
         b: b,
         c: c,
         normal: scale(normal, 1 / area2),
         area2: area2,
         center: center,
         edge: edge
       }}
    else
      {:error, :invalid_mesh}
    end
  end

  @empty %{
    observed: %{},
    best: nil,
    excluded: nil,
    corner: nil,
    samples: 0,
    corner_samples: 0,
    excluded_samples: 0,
    refined_samples: 0,
    missing: false
  }

  defp sample(triangles, %{kind: :overhang, metadata: config, scope: scope}, _) do
    for t <- triangles, not contact?(t, config), reduce: @empty do
      acc ->
        up = config.build_direction
        downward = max(0, -dot(t.normal, up))
        angle = :math.atan2(downward, norm(RayTree.cross(t.normal, up))) * 180 / :math.pi()
        route = Scope.route(scope, t, t.center, nil)
        accept(acc, %{measured: angle, normal: t.normal, point: t.center}, :overhang, route)
    end
  end

  defp sample(triangles, config, remaining) do
    axis = config.metadata[:normal]
    triangles = Corners.tag(triangles)
    tree = RayTree.build(triangles)

    for t <- triangles,
        direction = inward(t.normal, axis),
        direction != nil,
        origin <- points(t, config.subdivisions),
        reduce: @empty do
      acc ->
        ray = fn point, samples ->
          cast(tree, t, point, direction, axis, samples, config.scope)
        end

        next = ray.(origin, acc)

        # If the sole probe on a coarse facet was inconclusive, also sample the
        # three corner subtriangles (the fourth center is the original point).
        if config.subdivisions == 1 and next.excluded_samples > acc.excluded_samples do
          refined = next.refined_samples + 3
          if refined > remaining, do: throw(:sample_limit)

          for v <- [t.a, t.b, t.c], reduce: %{next | refined_samples: refined} do
            samples -> ray.(add(origin, scale(sub(v, origin), 0.5)), samples)
          end
        else
          next
        end
    end
  end

  defp cast(tree, facet, origin, direction, axis, acc, scope) do
    case RayTree.first_hit(tree, facet, origin, direction) do
      nil ->
        {keep, feature} = Scope.route(scope, facet, origin, nil)
        if keep or not is_nil(feature), do: %{acc | missing: true}, else: acc

      {distance, point, exit} = hit ->
        {keep, _} = route = Scope.route(scope, facet, origin, hit)
        # Project both normals into the same plane for feature widths.
        opposite = inward(exit.normal, axis)
        span = %{measured: distance, point_a: origin, point_b: point}

        cond do
          opposite && dot(direction, opposite) <= @opposed ->
            accept(acc, span, :width, route)

          not keep ->
            acc

          Corners.along_edge?(facet, exit, origin, point) ->
            %{
              acc
              | corner: worst(acc.corner, span, :width),
                corner_samples: acc.corner_samples + 1
            }

          true ->
            # A long oblique chord can cross a very shallow wall. Assess its
            # component perpendicular to the exit plane, not the chord length.
            projected = inward(exit.normal, axis, 0)
            depth = if projected, do: distance * abs(dot(direction, projected)), else: 0.0
            excluded = Map.put(span, :depth_mm, depth)

            %{
              acc
              | excluded: worst(acc.excluded, excluded, :excluded),
                excluded_samples: acc.excluded_samples + 1
            }
        end
    end
  end

  defp accept(acc, _, _, {false, nil}), do: acc

  defp accept(acc, witness, kind, {true, nil}) do
    %{acc | best: worst(acc.best, witness, kind), samples: acc.samples + 1}
  end

  defp accept(acc, witness, kind, {keep, name}) do
    witness = Map.put(witness, :feature, name)
    acc = %{acc | observed: record(acc.observed, name, witness, kind, 1)}
    if keep, do: accept(acc, witness, kind, {true, nil}), else: acc
  end

  defp record(observed, name, witness, kind, count) do
    previous = Map.get(observed, name)
    samples = if previous, do: previous.samples + count, else: count
    best = worst(previous, witness, kind)
    Map.put(observed, name, Map.put(best, :samples, samples))
  end

  defp contact?(_, %{reference_point: nil}), do: false

  defp contact?(triangle, opts) do
    Enum.all?([triangle.a, triangle.b, triangle.c], fn p ->
      abs(dot(sub(p, opts.reference_point), opts.build_direction)) <= opts.contact_tolerance
    end)
  end

  defp inward(normal, axis, cap \\ @cap)
  defp inward(normal, nil, _), do: scale(normal, -1)

  defp inward(normal, axis, cap) do
    projection = sub(normal, scale(axis, dot(normal, axis)))
    length = norm(projection)
    if length > cap, do: scale(projection, -1 / length)
  end

  # Barycentres of n² equal-area subtriangles, including the inverted ones.
  defp points(t, 1), do: [t.center]

  defp points(t, n) do
    ab = sub(t.b, t.a)
    ac = sub(t.c, t.a)

    for i <- 0..(n - 1), j <- 0..(n - i - 1), k <- [1, 2], i + j + k <= n do
      add(t.a, add(scale(ab, (i + k / 3) / n), scale(ac, (j + k / 3) / n)))
    end
  end

  defp worst(nil, witness, _), do: witness
  defp worst(best, nil, _), do: best

  defp worst(best, witness, :overhang),
    do: if(witness.measured > best.measured, do: witness, else: best)

  defp worst(best, witness, :excluded),
    do: if(witness.depth_mm < best.depth_mm, do: witness, else: best)

  defp worst(best, witness, _),
    do: if(witness.measured < best.measured, do: witness, else: best)

  defp norm(v), do: :math.sqrt(dot(v, v))
end
