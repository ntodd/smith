defmodule Smith.SVG.Inlay do
  @moduledoc false
  alias Smith.{Geometry, Part, Plane}
  alias Smith.SVG.Geometry, as: G

  # Keep the same transform for every paint. A list selection can differ
  # from document order, so restore it before processing topmost paint first.
  def layers(elements, opts, scale, shift, frame) do
    mode = Keyword.get(opts, :mode, :painted)

    elements
    |> Enum.sort_by(& &1.index, :desc)
    |> Stream.flat_map(fn element ->
      id = element.id || element.index

      for {kind, layer_mode} <- paints(element.style["paint-order"], mode, id),
          paint = element.style[Atom.to_string(kind)],
          paint != "none",
          shape = G.build([element], Keyword.put(opts, :mode, layer_mode), scale),
          G.unwrap(OCEx.faces(shape)) != [] do
        placed = shape |> OCEx.translate(shift) |> G.unwrap() |> Plane.place(frame) |> G.unwrap()
        {id, kind, paint, placed}
      end
    end)
  end

  # The SVG list is back to front. Omitted operations follow in standard
  # order. Marker artwork is already rejected by the document parser.
  defp paints(_, :fill, _), do: [{:fill, :fill}]
  defp paints(_, :strokes, _), do: [{:stroke, :strokes}]

  defp paints(order, :painted, id) do
    tokens = if order in [nil, "normal"], do: [], else: String.split(order)

    if tokens -- ~w(fill stroke markers) != [],
      do: fail(%{element: id, reason: {:unsupported_style, "paint-order"}})

    case Enum.find(tokens, &(&1 != "markers")) do
      "stroke" -> [{:fill, :fill}, {:stroke, :strokes}]
      _ -> [{:stroke, :strokes}, {:fill, :fill}]
    end
  end

  def build(base, layers, frame, opts) do
    {depth, direction, tolerance, background, palette} = options(opts)

    unless is_struct(base, Smith.Model) or is_struct(base, Smith.Result),
      do: fail(:invalid_recipe)

    %{shape: body} = base |> Geometry.result() |> G.unwrap() |> Part.region_solid() |> G.unwrap()
    inward = if direction == :positive, do: frame.n, else: Plane.scale(frame.n, -1)
    surface = surface(body, frame.origin, inward)

    inserts =
      for {material, faces} <- visible(layers, surface, palette, background) do
        profile = G.union(faces)
        check_depth(profile, body, inward, depth)
        {material, OCEx.extrude(profile, Plane.scale(inward, depth)) |> G.unwrap()}
      end

    pocket = cut_pockets(body, inserts)

    Enum.reduce(
      [{background, pocket} | inserts],
      Part.new(opts[:name], volume_tolerance: tolerance),
      fn {material, shape}, part ->
        model = shape |> Geometry.snapshot() |> G.unwrap() |> Smith.from_result()
        Part.region(part, material.id, model, material: material)
      end
    )
    |> Smith.evaluate()
    |> G.unwrap()
  end

  defp cut_pockets(body, []), do: body

  defp cut_pockets(body, inserts) do
    body
    |> OCEx.cut_many(Enum.map(inserts, &elem(&1, 1)))
    |> G.unwrap()
    |> OCEx.clean()
    |> G.unwrap()
  end

  defp options(opts) do
    unless Geometry.options(opts, [
             :name,
             :depth,
             :direction,
             :base_material,
             :materials,
             :volume_tolerance
           ]),
           do: fail(:invalid_options)

    depth = opts[:depth]
    direction = Keyword.get(opts, :direction, :positive)
    tolerance = Keyword.get(opts, :volume_tolerance, 0)
    mapping = opts[:materials]

    unless is_number(depth) and depth > 1.0e-7 and direction in [:positive, :negative] and
             is_number(tolerance) and tolerance >= 0 and is_map(mapping) and
             not is_struct(mapping) and Keyword.has_key?(opts, :name),
           do: fail(:invalid_options)

    background = Part.normalize_material(opts[:base_material]) |> G.unwrap()
    palette = palette(mapping, background)
    {depth, direction, tolerance, background, palette}
  end

  defp palette(paints, background) do
    {mapping, _} =
      Enum.reduce(paints, {%{}, %{background.id => background}}, fn {key, value},
                                                                    {mapping, ids} ->
        unless is_binary(key), do: fail(:invalid_options)
        m = if value == :base, do: background, else: G.unwrap(Part.normalize_material(value))
        if Map.get(ids, m.id, m) != m, do: fail({:conflicting_material, m.id})
        {Map.put(mapping, key, m), Map.put(ids, m.id, m)}
      end)

    mapping
  end

  defp surface(body, origin, inward) do
    faces =
      for face <- G.unwrap(OCEx.faces(body)),
          %{type: :plane, center: center, normal: n} <- [G.unwrap(OCEx.face_info(face))],
          Geometry.norm(Plane.add(n, inward)) < 1.0e-9,
          abs(Plane.dot(Plane.sub(center, origin), inward)) < 1.0e-7,
          do: face

    if faces == [], do: fail(:no_inlay_surface)
    G.union(faces)
  end

  # Consume the painted footprint even when it maps back to the substrate.
  # This lets a white mark hide earlier ink without creating another solid.
  defp visible(layers, surface, palette, background) do
    {_, groups} =
      Enum.reduce(layers, {surface, %{}}, fn {id, kind, paint, shape}, {free, groups} ->
        common = OCEx.common(free, shape) |> G.unwrap()

        case G.unwrap(OCEx.faces(common)) do
          [] ->
            {free, groups}

          faces ->
            m = Map.get_lazy(palette, paint, fn -> fail({:unmapped_paint, id, kind, paint}) end)

            groups =
              if m == background, do: groups, else: Map.update(groups, m, faces, &(faces ++ &1))

            {G.unwrap(OCEx.cut(free, shape)), groups}
        end
      end)

    Enum.sort_by(groups, fn {m, _} -> m.id end)
  end

  # A full-volume probe also detects a thin floor over a local recess.
  # A little extra travel distinguishes a flush breakthrough from a blind pocket.
  defp check_depth(profile, body, inward, depth) do
    probe = OCEx.extrude(profile, Plane.scale(inward, depth + 0.0001)) |> G.unwrap()
    outside = OCEx.cut(probe, body) |> G.unwrap()
    unless G.unwrap(OCEx.solids(outside)) == [], do: fail(:inlay_breakthrough)
  end

  defp fail(reason), do: throw({:svg, reason})
end
