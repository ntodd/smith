defmodule Smith.Features.Envelope do
  @moduledoc false
  alias Smith.{Geometry, Model, Plane, Result}
  alias Smith.Features.Draft
  alias Smith.Inspection.{RayTree, TravelPath}

  @epsilon 1.0e-7

  defguardp valid_extent(distance, draft)
            when is_number(distance) and distance > @epsilon and distance < 1.0e154 and
                   is_number(draft) and
                   draft >= 0 and draft < 90

  def evaluate(reference, opts, eval) do
    with true <- Geometry.options(opts, [:direction, :distance, :clearance, :draft]),
         true <- Keyword.has_key?(opts, :direction),
         draft = Keyword.get(opts, :draft, 0),
         true <- valid_extent(opts[:distance], draft),
         {:ok, unit} <- direction(opts[:direction]),
         {:ok, parts} <- prepare(reference, Keyword.get(opts, :clearance, 0), eval) do
      build(parts, unit, opts[:distance], draft)
    else
      false -> {:error, :invalid_options}
      error -> error
    end
  end

  def direction(vector) do
    case Geometry.unit(vector) do
      {:ok, unit} -> {:ok, unit}
      {:error, :invalid_options} -> {:error, :invalid_direction}
    end
  end

  def prepare(reference, clearance, eval) do
    with {:ok, refs} <- references(reference),
         {:ok, amounts} <- allowances(refs, clearance) do
      Geometry.collect(refs, fn {name, source} ->
        with {:ok, body} <- shape(source, eval),
             :ok <- TravelPath.validate(body),
             do: {:ok, %{name: name, shape: body, clearance: Map.fetch!(amounts, name)}}
      end)
    end
  end

  defp references(%Model{} = tool), do: {:ok, [{"tool", tool}]}
  defp references(%Result{} = tool), do: {:ok, [{"tool", tool}]}
  defp references(refs) when refs == %{}, do: {:error, :invalid_options}
  defp references(refs) when is_map(refs) and not is_struct(refs), do: named(refs)
  defp references(_), do: {:error, :invalid_recipe}

  defp named(map) do
    with {:ok, pairs} <- Geometry.names(map) do
      if Enum.all?(pairs, fn {name, _} -> String.valid?(name) and String.trim(name) != "" end),
        do: {:ok, pairs},
        else: {:error, :invalid_name}
    end
  end

  defp allowances(refs, map) when is_map(map) and not is_struct(map) do
    with {:ok, pairs} <- named(map),
         true <- Enum.map(refs, &elem(&1, 0)) == Enum.map(pairs, &elem(&1, 0)),
         true <- Enum.all?(pairs, fn {_, amount} -> allowance?(amount) end) do
      {:ok, Map.new(pairs)}
    else
      false -> {:error, :invalid_options}
      error -> error
    end
  end

  defp allowances(refs, amount) do
    if allowance?(amount),
      do: {:ok, Map.new(refs, fn {name, _} -> {name, amount} end)},
      else: {:error, :invalid_options}
  end

  defp allowance?(value), do: is_number(value) and (value == 0 or value > @epsilon)

  defp shape(%Model{} = model, eval), do: eval.(model)

  defp shape(%Result{} = result, _) do
    with {:ok, checked} <- Geometry.result(result), do: {:ok, checked.shape}
  end

  defp shape(_, _), do: {:error, :invalid_recipe}

  def build([_ | _] = parts, unit, distance, draft) when valid_extent(distance, draft) do
    displacement = Plane.scale(unit, distance)

    with {:ok, groups} <-
           Geometry.collect(parts, fn part ->
             with {:ok, swept} <- sweep(part.shape, displacement),
                  {:ok, clean} <- OCEx.clean(swept),
                  {:ok, wider} <- Draft.expand(clean, unit, draft),
                  do: offset(wider, part.clearance)
           end) do
      union(Enum.concat(groups))
    end
  end

  def build(_, _, _, _), do: {:error, :invalid_options}

  defp offset(body, clearance) when clearance == 0, do: {:ok, [body]}

  defp offset(body, clearance) do
    # OCEx offsets compound members independently; newly overlapping members must be fused.
    with {:ok, expanded} <- OCEx.offset(body, clearance, join: :arc), do: OCEx.solids(expanded)
  end

  defp union([body]), do: {:ok, body}

  defp union([body | others]) do
    with {:ok, fused} <- OCEx.fuse_many(body, others), do: OCEx.clean(fused)
  end

  defp sweep(body, vector) do
    if Code.ensure_loaded?(OCEx) and function_exported?(OCEx, :swept_volume, 2) do
      apply(OCEx, :swept_volume, [body, vector])
    else
      with {:ok, solids} <- OCEx.solids(body),
           {:ok, paths} <- Geometry.collect(solids, &prism_sweep(&1, vector)) do
        union(paths)
      end
    end
  end

  # On OCEx 0.5, each ray leaves the original material through a forward face.
  # Extruding all such faces fills every interval traversed after each exit.
  defp prism_sweep(body, vector) do
    tolerance = min(@epsilon, Geometry.norm(vector) * 1.0e-14)

    with {:ok, faces} <- OCEx.faces(body),
         {:ok, prisms} <- Geometry.collect(faces, &prism(&1, vector, tolerance)) do
      OCEx.fuse_many(body, Enum.reject(prisms, &is_nil/1))
    else
      {:error, :unsupported_operation} -> transverse_cylinder(body, vector, tolerance)
      error -> error
    end
  end

  # A right cylinder pulled sideways has a rectangular axial section. Its
  # prism joins the two semicircular ends without stepping around the arcs.
  defp transverse_cylinder(body, vector, tolerance) do
    with {:ok, faces} <- OCEx.faces(body),
         {:ok, infos} <- Geometry.collect(faces, &OCEx.face_info/1),
         {[%{type: :cylinder, axis_direction: axis, axis_origin: center}], [a, b]} <-
           Enum.split_with(infos, &(&1.type == :cylinder)),
         true <- abs(Plane.dot(axis, vector)) <= tolerance,
         true <-
           Enum.all?(
             [a, b],
             &(&1.type == :plane and Geometry.norm(RayTree.cross(axis, &1.normal)) <= 1.0e-12)
           ),
         normal = RayTree.cross(axis, RayTree.cross(vector, axis)),
         {:ok, slice} <- OCEx.section(body, center, normal),
         {:ok, bridge} <- OCEx.extrude(slice, vector),
         {:ok, tip} <- OCEx.translate(body, vector) do
      OCEx.fuse_many(body, [bridge, tip])
    else
      {:error, _} = error -> error
      _ -> {:error, :unsupported_operation}
    end
  end

  defp prism(face, vector, tolerance) do
    with {:ok, info} <- OCEx.face_info(face) do
      case info do
        %{type: :plane, normal: normal} ->
          advance = Plane.dot(normal, vector)

          cond do
            advance <= tolerance -> {:ok, nil}
            advance <= @epsilon -> {:error, :sweep_failed}
            true -> OCEx.extrude(face, vector)
          end

        %{type: :cylinder, axis_direction: axis} ->
          # A dot product can round to one even with a measurable lateral displacement.
          if Geometry.norm(RayTree.cross(axis, vector)) <= tolerance,
            do: {:ok, nil},
            else: {:error, :unsupported_operation}

        _ ->
          {:error, :unsupported_operation}
      end
    end
  end
end
