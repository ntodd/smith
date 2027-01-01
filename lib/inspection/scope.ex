defmodule Smith.Inspection.Scope do
  @moduledoc false
  alias Smith.{Boolean, Geometry, Inspection, Options, Part, Selector}
  alias Smith.Inspection.{Sampling, TravelPath}

  # Pairwise assignment checks use native intersections. Keep this independent
  # of the tessellation budget and of the user's design tolerance.
  @max_features 32
  @max_mask_solids 256
  @epsilon 1.0e-7

  def measure(result, kind, opts, registry) do
    with {:ok, mode, names, limits} <- selection(opts),
         {:ok, all} <- registry,
         {:ok, selected} <- Geometry.collect(names, &lookup(all, &1)),
         {:ok, scope} <- plan(result, selected, all, kind, mode),
         {:ok, measurement} <- Sampling.measure(result, kind, limits, scope) do
      {observed, measurement} = Map.pop!(measurement, :observed)

      measurement =
        case {mode, measurement} do
          {:except, %{feature: name}} ->
            measurement |> Map.delete(:feature) |> Map.put(:crosses_feature, name)

          _ ->
            measurement
        end

      details =
        for f <- selected do
          Map.merge(f.metadata, Map.get(observed, f.name, %{samples: 0, measured: nil}))
        end

      missing =
        for %{name: name, samples: 0} <- details, do: %{reason: :no_samples, feature: name}

      errors = measurement.errors ++ missing

      errors =
        if errors == [] and is_nil(measurement.measured),
          do: [%{reason: :no_samples}],
          else: errors

      rule = %{
        kind: kind,
        scope: mode,
        features: names,
        tolerance: limits[:tolerance],
        expected: if(kind == :overhang, do: limits[:maximum], else: limits[:minimum])
      }

      {:ok,
       Map.merge(measurement, %{
         scope: %{mode: mode, names: names, features: details},
         matched_rule: rule,
         errors: errors
       })}
    end
  end

  defp selection(opts) do
    with :ok <- if(Keyword.keyword?(opts), do: :ok, else: Options.malformed()),
         {[{mode, requested}], limits} <- Keyword.split(opts, [:only, :except]),
         true <- requested != [] and valid_count?(requested) and Enum.all?(requested, &name?/1) do
      names = Enum.map(requested, &to_string/1)

      if Enum.uniq(names) == names,
        do: {:ok, mode, names, limits},
        else: {:error, :duplicate_feature}
    else
      {:error, _} = error -> error
      {[{key, _}, {key, _} | _], _} -> Options.duplicate(key)
      {[_, {key, _} | _], _} -> Options.conflict(key)
      false -> Options.invalid(if(Keyword.has_key?(opts, :only), do: :only, else: :except))
    end
  end

  defp valid_count?(names) when length(names) <= @max_features, do: true
  defp valid_count?(_), do: false

  defp name?(n) when is_atom(n) and not is_nil(n), do: name?(Atom.to_string(n))
  defp name?(n), do: is_binary(n) and String.valid?(n) and String.trim(n) != ""

  defp lookup(features, name) do
    case Map.fetch(features, name) do
      :error -> {:error, :unknown_feature}
      ok -> ok
    end
  end

  # Resolve the registry, not just this rule's names: two different rules may
  # otherwise silently claim the same material.
  def resolve_features(result, features) do
    with true <- is_map(features) and map_size(features) <= @max_features,
         true <- Enum.all?(Map.keys(features), &name?/1),
         {:ok, pairs} <- Geometry.names(features),
         {:ok, entries} <-
           Geometry.collect(pairs, fn {name, definition} ->
             with {:ok, feature} <- resolve(result, definition),
                  {:ok, bounds} <- OCEx.bounds(feature.occupied) do
               metadata =
                 Map.merge(feature.metadata, %{
                   name: name,
                   kind: feature.kind,
                   source_revision: result.revision
                 })

               {:ok, Map.merge(feature, %{name: name, bounds: bounds, metadata: metadata})}
             end
           end),
         :ok <- disjoint(entries) do
      {:ok, Map.new(entries, &{&1.name, &1})}
    else
      false -> Options.invalid(:features)
      error -> error
    end
  rescue
    ArithmeticError -> {:error, :numerical_failure}
  end

  defp resolve(result, {:at_revision, revision, definition}) do
    if result.revision == revision,
      do: resolve(result, definition),
      else: {:error, :revision_mismatch}
  end

  defp resolve(result, {:added, before, revision}),
    do: resolve(result, {:added, before, result, revision})

  defp resolve(result, {:added, before, after_source, revision}) do
    with true <- result.revision == revision,
         {:ok, first} <- solid(before),
         {:ok, last} <- solid(after_source),
         {:ok, delta} <- Inspection.compare(first, last),
         :ok <- retained(result, last) do
      cond do
        delta.removed_mm3 != 0 ->
          {:error, :non_additive_feature}

        delta.added_mm3 <= 0 ->
          {:error, :empty_feature}

        true ->
          metadata =
            Map.take(delta, [:before_revision, :after_revision, :added_revision, :added_mm3])

          original = if last.revision == revision, do: first.shape

          {:ok,
           %{kind: :added, occupied: delta.added.shape, original: original, metadata: metadata}}
      end
    else
      false -> {:error, :revision_mismatch}
      error -> error
    end
  end

  defp resolve(%Part.Result{regions: regions}, {:region, key}) do
    case name?(key) && Enum.find(regions, &(&1.name == to_string(key))) do
      %{result: result, name: name} ->
        {:ok,
         %{
           kind: :region,
           occupied: result.shape,
           metadata: %{region: name, region_revision: result.revision}
         }}

      _ ->
        {:error, :unknown_region}
    end
  end

  defp resolve(_, {:region, _}), do: {:error, :unknown_region}

  defp resolve(result, {:face, selector}) do
    case Selector.select(result.shape, :faces, selector) do
      {:ok, []} ->
        {:error, :empty_selection}

      {:ok, [face]} ->
        with {:ok, info} <- OCEx.face_info(face) do
          {:ok, %{kind: :face, occupied: face, metadata: Map.take(info, [:type, :area, :center])}}
        end

      {:ok, _} ->
        {:error, :ambiguous_selection}

      error ->
        error
    end
  end

  defp resolve(result, {:solid, source}) do
    with {:ok, mask} <- solid(source) do
      spatial(result, :solid, mask.shape, %{reference_revision: mask.revision})
    end
  end

  defp resolve(result, {:bounds, {low, high} = bounds}) do
    with true <- Geometry.point?(low) and Geometry.point?(high),
         {x, y, z} when x > 0 and y > 0 and z > 0 <- Smith.Plane.sub(high, low),
         {:ok, box} <- OCEx.box(x, y, z),
         {:ok, shape} <- OCEx.translate(box, low) do
      spatial(result, :bounds, shape, %{bounds: bounds})
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_bounds}
    end
  end

  defp resolve(_, _), do: {:error, :invalid_feature}

  defp solid(source) do
    with {:ok, result} <- Geometry.result(source),
         :ok <- TravelPath.validate(result.shape),
         do: {:ok, result}
  end

  defp retained(%{revision: r}, %{revision: r}), do: :ok

  defp retained(target, stage) do
    with {:ok, before} <- Boolean.merged(stage.shape),
         {:ok, current} <- Boolean.merged(target.shape),
         {:ok, {removed, _}} <- Boolean.cut(before, [current]),
         {:ok, solids} <- OCEx.solids(removed) do
      if solids == [], do: :ok, else: {:error, :revision_mismatch}
    end
  end

  # The intersection validates assignment and overlap only. Its invented cut
  # faces must never enter the tessellation or become measurement endpoints.
  defp spatial(result, kind, mask, metadata) do
    with {:ok, body} <- Boolean.merged(result.shape),
         {:ok, mask} <- Boolean.merged(mask),
         {:ok, mask} <- Boolean.united(mask),
         {:ok, {common, _}} <- Boolean.common(body, {mask, :plain}),
         {:ok, volume} <- OCEx.volume(common) do
      if volume > 0 do
        {:ok, %{kind: kind, occupied: common, mask: mask, metadata: metadata}}
      else
        {:error, :disjoint_feature}
      end
    end
  end

  defp disjoint([]), do: :ok

  defp disjoint([a | rest]) do
    with :ok <- against(a, rest), do: disjoint(rest)
  end

  defp against(_, []), do: :ok

  defp against(a, [b | rest]) do
    if separate?(a.bounds, b.bounds) do
      against(a, rest)
    else
      measure = if a.kind == :face or b.kind == :face, do: &OCEx.area/1, else: &OCEx.volume/1

      with {:ok, {common, _}} <-
             Boolean.common({a.occupied, :unknown}, {b.occupied, :unknown}),
           {:ok, amount} <- measure.(common) do
        if amount > 0, do: {:error, :overlapping_features}, else: against(a, rest)
      end
    end
  end

  defp separate?({a, b}, {c, d}) do
    Enum.any?(0..2, &(elem(b, &1) < elem(c, &1) or elem(d, &1) < elem(a, &1)))
  end

  # Operations and regions identify real material, including a buried wall or
  # flush inlay. Overhangs, in contrast, exist only on the installed exterior.
  defp plan(result, selected, all, kind, mode) do
    {materials, masks} = Enum.split_with(selected, &material?(&1, kind))
    {faces, volumes} = Enum.split_with(masks, &(&1.kind == :face))
    remapped = materials != [] or (kind == :feature_width and is_struct(result, Part.Result))

    # A shared boundary has zero volume but may still own a probe. Only
    # neighboring masks can compete, and only a selected probe needs the test.
    names = Enum.map(volumes, & &1.name)

    neighbors =
      for {name, f} <- all,
          name not in names and f.kind != :face and not material?(f, kind),
          Enum.any?(volumes, &(not separate?(f.bounds, &1.bounds))),
          do: f

    with {:ok, prepared} <- prepare_volumes(volumes ++ neighbors, @max_mask_solids) do
      {volumes, neighbors} = Enum.split(prepared, length(volumes))

      {:ok,
       %{
         mode: mode,
         materials: materials,
         faces: faces,
         volumes: volumes,
         neighbors: neighbors,
         remapped: remapped,
         remainder: mode == :except or masks != [],
         feature: nil
       }}
    end
  end

  defp material?(f, kind), do: kind != :overhang and f.kind in [:added, :region]

  # Point containment is a per-solid query for every candidate probe.
  defp prepare_volumes([], _), do: {:ok, []}

  defp prepare_volumes([%{kind: :bounds} = f | rest], remaining) do
    with {:ok, tail} <- prepare_volumes(rest, remaining), do: {:ok, [f | tail]}
  end

  defp prepare_volumes([f | rest], remaining) do
    shape = Map.get(f, :mask, f.occupied)

    with {:ok, solids} <- OCEx.solids(shape),
         n = length(solids),
         true <- n <= remaining,
         {:ok, parts} <-
           Geometry.collect(solids, fn s ->
             with {:ok, bounds} <- OCEx.bounds(s), do: {:ok, {s, bounds}}
           end),
         {:ok, tail} <- prepare_volumes(rest, remaining - n) do
      {:ok, [Map.put(f, :parts, parts) | tail]}
    else
      false -> {:error, :sample_limit}
      error -> error
    end
  end

  # Feature widths already traverse each material region separately.
  def partition(%{materials: []}, shape, info), do: {:ok, [{shape, info}]}

  def partition(scope, shape, %{region: name} = info) do
    case Enum.find(scope.materials, &(&1.metadata[:region] == name)) do
      nil ->
        additions = Enum.filter(scope.materials, &(&1.kind == :added))

        with {:ok, pieces} <-
               Geometry.collect(additions, fn f ->
                 with {:ok, {common, _}} <-
                        Boolean.common({shape, :unknown}, {f.occupied, :unknown}),
                      {:ok, solids} <- OCEx.solids(common) do
                   {:ok, if(solids != [], do: %{f | occupied: common, original: nil})}
                 end
               end) do
          divide(shape, info, Enum.reject(pieces, &is_nil/1), scope.remainder)
        end

      f ->
        {:ok, [{shape, Map.put(info, :feature, f.name)}]}
    end
  end

  def partition(scope, shape, info), do: divide(shape, info, scope.materials, scope.remainder)

  defp divide(shape, info, materials, include_rest) do
    pieces =
      for f <- materials do
        metadata = Map.take(f.metadata, [:region, :region_revision])
        {f.occupied, Map.merge(info, Map.put(metadata, :feature, f.name))}
      end

    with {:ok, remaining} <- remainder(shape, materials, include_rest) do
      {:ok, if(remaining, do: [{remaining, info} | pieces], else: pieces)}
    end
  end

  defp remainder(_, _, false), do: {:ok, nil}
  defp remainder(shape, [], _), do: {:ok, shape}
  defp remainder(_, [%{original: shape}], _) when not is_nil(shape), do: {:ok, shape}

  defp remainder(shape, features, _) do
    # Solids that touch keep the walls between them, as they do without a feature.
    with {:ok, body} <- Boolean.merged(shape),
         {:ok, {rest, _}} <- Boolean.cut(body, Enum.map(features, &{&1.occupied, :unknown})),
         {:ok, solids} <- OCEx.solids(rest) do
      if solids == [], do: {:ok, nil}, else: OCEx.clean(rest)
    end
  end

  # Weld preserves order but may remove triangles. Do not guess face indices
  # if that happened: facet centroids need not lie on the exact curved face.
  # OCCT GeomAbs_Plane in OCEx.mesh/3 face_types
  @plane 0
  def tag(nil, _, _, triangles), do: {:ok, triangles}
  def tag(%{faces: [], volumes: []}, _, _, triangles), do: {:ok, triangles}
  def tag(%{feature: name}, _, _, triangles) when not is_nil(name), do: {:ok, triangles}

  def tag(scope, shape, raw, triangles) do
    if scope.faces == [] and Enum.all?(raw.face_types, &(&1 == @plane)) do
      {:ok, triangles}
    else
      tag_faces(scope, shape, raw, triangles)
    end
  end

  defp tag_faces(scope, shape, raw, triangles) do
    with {:ok, faces} <- OCEx.faces(shape),
         true <- length(faces) == length(raw.triangles_per_face),
         true <- length(faces) == length(raw.face_types),
         true <- length(triangles) == length(raw.triangles) do
      groups = [faces, raw.face_types, raw.triangles_per_face]

      {tagged, []} =
        Enum.zip_reduce(groups, {[], triangles}, fn [face, type, n], state ->
          name = native(face_name(face, scope.faces, scope.remapped))
          tags = if name, do: %{feature: name}, else: %{}
          tag_face(surface(tags, face, type, scope.volumes), n, state)
        end)

      {:ok, Enum.reverse(tagged)}
    else
      false -> {:error, :invalid_mesh}
      error -> error
    end
  end

  defp tag_face(_, 0, state), do: state

  defp tag_face(tags, n, {tagged, [triangle | rest]}) do
    tag_face(tags, n - 1, {[Map.merge(triangle, tags) | tagged], rest})
  end

  defp surface(tags, _, @plane, _), do: tags
  defp surface(tags, _, _, []), do: tags

  defp surface(tags, face, _, volumes) do
    bounds = native(OCEx.bounds(face))

    if Enum.any?(volumes, &(not separate?(bounds, &1.bounds))) do
      # OCEx.closest_points/2 needs a vertex. Reuse one template per face
      # and project to this trimmed face, never to a nearby wall or mask.
      case native(OCEx.vertices(face)) do
        [v | _] -> Map.put(tags, :surface, {face, v, native(OCEx.point(v))})
        [] -> throw({:scope_error, :invalid_mesh})
      end
    else
      tags
    end
  end

  defp surface_point(%{surface: {face, vertex, origin}}, point) do
    probe = native(OCEx.translate(vertex, Smith.Plane.sub(point, origin)))
    native(OCEx.closest_points(face, probe)).point_a
  end

  defp surface_point(_, point), do: point

  defp face_name(_, [], _), do: {:ok, nil}

  defp face_name(face, [f | rest], remapped) do
    with {:ok, same} <- OCEx.same?(face, f.occupied) do
      cond do
        same -> {:ok, f.name}
        remapped and covered?(face, f) -> {:ok, f.name}
        true -> face_name(face, rest, remapped)
      end
    end
  end

  # A region's exterior can form only part of a merged face on the union.
  # Bind a whole native face or fail rather than label unrelated triangles.
  defp covered?(face, f) do
    if separate?(native(OCEx.bounds(face)), f.bounds) do
      false
    else
      common = native(OCEx.common(face, f.occupied))
      shared = native(OCEx.area(common))

      cond do
        shared == 0 -> false
        abs(native(OCEx.area(face)) - shared) <= 1.0e-9 * shared -> true
        true -> throw({:scope_error, :ambiguous_selection})
      end
    end
  end

  def route(nil, _, _, _), do: {true, nil}

  def route(%{feature: name, mode: mode}, _, _, _) when not is_nil(name),
    do: {mode == :only, name}

  # A face can exclude a surface observation, never a span of material.
  def route(%{mode: mode}, %{feature: name}, _, hit),
    do: {mode == :only or not is_nil(hit), name}

  def route(scope, facet, origin, hit) do
    start = surface_point(facet, origin)

    match =
      Enum.reduce(scope.volumes, nil, fn f, match ->
        cond do
          not contains?(f, start) -> match
          is_nil(match) -> f
          true -> throw({:scope_error, :ambiguous_selection})
        end
      end)

    case match do
      nil ->
        {scope.mode == :except, nil}

      f ->
        if Enum.any?(scope.neighbors, &contains?(&1, start)),
          do: throw({:scope_error, :ambiguous_selection})

        {scope.mode == :only or crosses?(f, start, hit), f.name}
    end
  end

  defp contains?(%{kind: :bounds, metadata: m}, point), do: within?(point, m.bounds)

  defp contains?(f, point) do
    within?(point, f.bounds) and
      Enum.any?(f.parts, fn {shape, bounds} ->
        within?(point, bounds) and native(OCEx.distance_to_point(shape, point)) <= @epsilon
      end)
  end

  defp within?({x, y, z}, {{a, b, c}, {u, v, w}}) do
    x >= a - @epsilon and y >= b - @epsilon and z >= c - @epsilon and
      x <= u + @epsilon and y <= v + @epsilon and z <= w + @epsilon
  end

  # A rule can observe a span from either end. An exception on a volume can
  # waive it only if the *whole* chord lies inside, including across cavities.
  defp crosses?(_, _, nil), do: false

  defp crosses?(f, start, {_, point, exit}) do
    finish = surface_point(exit, point)

    cond do
      not contains?(f, finish) ->
        true

      f.kind == :bounds ->
        false

      true ->
        edge = native(OCEx.edge(start, finish))
        outside = native(OCEx.cut(edge, f.mask))
        native(OCEx.length(outside)) > 0
    end
  end

  defp native({:ok, value}), do: value
  defp native({:error, reason}), do: throw({:scope_error, reason})
end
