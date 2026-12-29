defmodule Smith.Inspection.Bridges do
  @moduledoc false
  alias Smith.{Geometry, Mesh, Plane, PrintPlacement, PrintProfile}
  alias Smith.Inspection.{LayerCoverage, RayTree}

  @keys ~w(profile resolution max_samples directions build_direction print_rotation print_offset on_bed)a
  @eps 1.0e-7
  @angular 0.2
  @max_float 1.7976931348623157e308

  def inspect_source(source, opts) do
    with true <- Geometry.options(opts, @keys),
         profile = Keyword.get_lazy(opts, :profile, fn -> PrintProfile.preset(:pla) end),
         :ok <- PrintProfile.validate(profile),
         resolution = Keyword.get(opts, :resolution, profile.extrusion_width),
         true <- is_number(resolution) and resolution > 0 and resolution <= @max_float,
         limit = Keyword.get(opts, :max_samples, 100_000),
         true <- limit in 1..1_000_000,
         {:ok, result} <- Geometry.result(source),
         {:ok, shape, placement} <-
           PrintPlacement.resolve(result.shape, PrintPlacement.inspection_options(opts)),
         {:ok, axes} <- directions(Keyword.fetch(opts, :directions), placement),
         {:ok, solids} <- OCEx.solids(shape),
         true <- solids != [] || {:error, :wrong_shape_type} do
      sampling = %{
        resolution: resolution,
        max_samples: limit,
        directions: opts[:directions],
        deflection_mm: max(0.001, min(0.05, resolution / 4)),
        angular_deflection_rad: @angular
      }

      report = %{
        kind: :bridges,
        method: :mesh_layer_coverage,
        source_revision: result.revision,
        profile_revision: profile.revision,
        profile: profile,
        placement: placement,
        sampling: sampling
      }

      result = inspect_solids(solids, profile, axes, report)
      {:ok, Map.put(result, :analysis_revision, revision(result))}
    else
      false -> {:error, :invalid_options}
      {:error, _} = error -> error
    end
  rescue
    ArithmeticError -> {:error, :invalid_options}
  end

  def revision(report) do
    report
    |> Map.delete(:analysis_revision)
    |> :erlang.term_to_binary([:deterministic])
    |> Geometry.hash()
  end

  defp directions(:error, _), do: {:ok, nil}

  defp directions({:ok, vectors}, placement) when is_list(vectors) and length(vectors) in 1..16 do
    u = PrintPlacement.unrotate(placement, {1, 0, 0})
    v = PrintPlacement.unrotate(placement, {0, 1, 0})
    up = PrintPlacement.up(placement)

    Enum.reduce_while(vectors, {:ok, []}, fn vector, {:ok, axes} ->
      with {:ok, n} <- Geometry.unit(vector),
           true <- abs(Plane.dot(up, n)) < 1.0e-10,
           axis = {Plane.dot(u, n), Plane.dot(v, n)},
           false <- LayerCoverage.parallel?(axes, axis) do
        {:cont, {:ok, [axis | axes]}}
      else
        _ -> {:halt, {:error, :invalid_options}}
      end
    end)
  end

  defp directions(_, _), do: {:error, :invalid_options}

  # The counters belong to one call. Charge before allocating strips, and bound
  # the work inside a sample separately (e.g. many overlapping contours).
  defp inspect_solids(solids, profile, axes, report) do
    counters = :counters.new(2, [])
    limit = report.sampling.max_samples

    charge = fn key, cost ->
      budget = if key == 1, do: limit, else: limit * 64
      if cost > budget - :counters.get(counters, key), do: throw(:sample_limit)
      :counters.add(counters, key, cost)
    end

    config = %{
      profile: profile,
      placement: report.placement,
      axes: axes,
      resolution: report.sampling.resolution,
      samples: &charge.(1, &1),
      work: &charge.(2, &1)
    }

    result =
      try do
        meshes = Enum.map(solids, &mesh(&1, report.sampling.deflection_mm, config))
        starts = Enum.flat_map(meshes, &sloped_start(&1, config))
        analyze(List.flatten(meshes), starts, config)
      rescue
        ArithmeticError -> inconclusive(:numerical_failure)
      catch
        :sample_limit -> inconclusive(:sample_limit)
        {:coverage, reason} -> inconclusive(reason)
      end

    stats = Map.put(report.sampling, :samples, :counters.get(counters, 1))
    Map.merge(%{report | sampling: stats}, result)
  end

  defp inconclusive(reason) do
    %{
      status: :error,
      coverage: :inconclusive,
      errors: [reason],
      findings: [],
      height_mm: nil,
      bed_contact_area_mm2: nil,
      unsupported_area_mm2: nil,
      support_required_area_mm2: nil
    }
  end

  defp mesh(solid, deflection, config) do
    with {:ok, raw} <- OCEx.mesh(solid, deflection, @angular),
         :ok <- config.samples.(length(raw.triangles)),
         mesh = Mesh.weld(raw),
         %{watertight: true, winding_consistent: true, volume: volume} when volume > 0 <-
           Mesh.inspect(mesh) do
      points = List.to_tuple(mesh.vertices)

      Enum.map(mesh.triangles, fn {i, j, k} ->
        facet(elem(points, i), elem(points, j), elem(points, k))
      end)
    else
      {:error, reason} -> throw({:coverage, reason})
      _ -> throw({:coverage, :invalid_mesh})
    end
  end

  defp facet({_, _, za} = a, {_, _, zb} = b, {_, _, zc} = c) do
    cross = RayTree.cross(Plane.sub(b, a), Plane.sub(c, a))
    size = :math.sqrt(Plane.dot(cross, cross))
    if size == 0, do: throw({:coverage, :invalid_mesh})
    {x, y, z} = normal = Plane.scale(cross, 1 / size)
    low = min(za, min(zb, zc))
    high = max(za, max(zb, zc))

    type =
      cond do
        z >= -1.0e-10 -> :other
        high - low <= @eps and abs(x) + abs(y) < 1.0e-9 -> :flat
        true -> :slope
      end

    %{a: a, b: b, c: c, low: low, high: high, type: type, normal: normal, area: -z * size / 2}
  end

  # A tilted solid may start on a vertex or an edge, with no horizontal
  # underside to initiate a sweep. Zero-area contact cannot anchor it in air.
  defp sloped_start(facets, config) do
    z = Enum.min_by(facets, & &1.low).low

    if z > 1.0e-6 and not Enum.any?(facets, &(&1.type == :flat and &1.low <= z + @eps)) do
      f = Enum.min_by(facets, & &1.low)
      vertex = Enum.min_by([f.a, f.b, f.c], &elem(&1, 2))
      point = PrintPlacement.unplace(config.placement, vertex)

      [
        %{
          classification: :unsupported_island,
          status: :failed,
          area_mm2: 0.0,
          point: point,
          start: point,
          finish: point,
          normal: nil,
          direction: PrintPlacement.unrotate(config.placement, {1, 0, 0}),
          angle: nil,
          span_mm: nil,
          maximum_span_mm: config.profile.maximum_bridge,
          supported_ends: 0,
          anchor_lengths_mm: {0.0, 0.0},
          layer: layer(z, config),
          previous_height_mm: max(0.0, z - config.profile.layer_height / 2),
          lanes: []
        }
      ]
    else
      []
    end
  end

  # Constant cross-sections need no layer loop. A horizontal addition can
  # only begin at a downward facet's actual elevation. Process those events in
  # order and keep only triangles intersecting the adjacent pair of layers.
  defp analyze(facets, starts, config) do
    ordered = Enum.sort_by(facets, & &1.low)
    bottom = hd(ordered).low
    top = Enum.max_by(ordered, & &1.high).high
    if bottom < -1.0e-6, do: throw({:coverage, :below_bed})
    levels = for f <- ordered, f.type == :flat, do: f.low
    slopes = for f <- ordered, f.type == :slope, do: slope(f, config)

    {_, _, _, bed, findings} =
      Enum.reduce(levels, {ordered, [], nil, 0.0, starts ++ slopes}, fn
        z, {_, _, last, _, _} = state when is_number(last) and z - last <= @eps ->
          state

        z, {remaining, active, _, bed, findings} ->
          previous = max(0.0, z - config.profile.layer_height / 2)
          {new, rest} = Enum.split_while(remaining, &(&1.low <= z + @eps))
          config.work.(length(active) + length(new))
          current = Enum.filter(new ++ active, &(&1.high >= previous - @eps))
          plane = %{height: z, previous: previous, layer: layer(z, config), bed: abs(z) <= 1.0e-6}
          {area, added} = LayerCoverage.inspect_layer(current, plane, config)
          {rest, current, z, bed + area, added ++ findings}
      end)

    if bed == 0 and findings == [], do: throw({:coverage, :no_samples})
    findings = Enum.sort_by(findings, &{&1.layer, &1.point, &1.classification})
    failed = Enum.filter(findings, &(&1.status == :failed))

    # Complete means all requested mesh samples, not exact slicing or a
    # guarantee that a particular extrusion path will print successfully.
    %{
      status: if(failed == [], do: :passed, else: :failed),
      coverage: :complete,
      errors: [],
      findings: findings,
      height_mm: top - bottom,
      bed_contact_area_mm2: bed,
      unsupported_area_mm2: Enum.sum(Enum.map(findings, & &1.area_mm2)),
      support_required_area_mm2: Enum.sum(Enum.map(failed, & &1.area_mm2))
    }
  end

  defp layer(z, config), do: 1 + floor(max(z + @eps, 0.0) / config.profile.layer_height)

  defp slope(f, config) do
    {x, y, z} = f.normal
    horizontal = :math.sqrt(x * x + y * y)
    angle = :math.atan2(-z, horizontal) * 180 / :math.pi()
    center = Plane.scale(Plane.add(Plane.add(f.a, f.b), f.c), 1 / 3)
    placement = config.placement
    point = PrintPlacement.unplace(placement, center)

    %{
      classification: :overhang,
      status: if(angle <= config.profile.maximum_overhang + 1.0e-9, do: :passed, else: :failed),
      angle: angle,
      maximum_angle: config.profile.maximum_overhang,
      normal: PrintPlacement.unrotate(placement, f.normal),
      triangle: Enum.map([f.a, f.b, f.c], &PrintPlacement.unplace(placement, &1)),
      area_mm2: f.area,
      point: point,
      direction: PrintPlacement.unrotate(placement, {x / horizontal, y / horizontal, 0}),
      start: point,
      finish: point,
      span_mm: nil,
      maximum_span_mm: config.profile.maximum_bridge,
      supported_ends: 0,
      anchor_lengths_mm: {0.0, 0.0},
      layer: layer(elem(center, 2), config),
      previous_height_mm: max(0.0, elem(center, 2) - config.profile.layer_height / 2),
      lanes: []
    }
  end
end
