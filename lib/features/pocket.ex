defmodule Smith.Features.Pocket do
  @moduledoc false
  alias Smith.{Boolean, Geometry, Options, Plane}
  alias Smith.Features.Envelope

  @options ~w(opening direction removal_direction clearance draft minimum_floor minimum_wall protected)a
  @linear 1.0e-7

  # The stock is a pair, as described in `Smith.Boolean`. So is the returned `shape`.
  def evaluate(stock, reference, options, eval) do
    with {:ok, cut} <- analyze(stock, reference, options, eval, :model) do
      case cut.violations do
        [] -> {:ok, cut.shape}
        [reason | _] -> {:error, reason}
      end
    end
  end

  def analyze({stock, _} = body, reference, options, eval, mode) do
    with :ok <- validate(options),
         :ok <- Smith.Inspection.TravelPath.validate(stock),
         {:ok, body} <- Boolean.check(body),
         {:ok, opening} <- opening(stock, Keyword.get(options, :opening, :top)),
         {:ok, direction} <- direction(options, opening.normal),
         {:ok, parts} <- Envelope.prepare(reference, Keyword.get(options, :clearance, 0), eval),
         {:ok, distance} <- travel(parts, opening, direction),
         {:ok, envelope} <-
           Envelope.build(parts, direction, distance, Keyword.get(options, :draft, 0)),
         {:ok, {removed, _} = removal, volume} <- removal(body, envelope),
         {:ok, remaining} <- remainder(body, envelope),
         {:ok, floor, wall} <- margins(stock, opening, envelope, removed, options, mode),
         {:ok, protected} <- protected(Keyword.get(options, :protected, %{}), removal, eval) do
      violations =
        for {reason, true} <- [
              insufficient_floor: below?(floor, options[:minimum_floor]),
              insufficient_wall: below?(wall, options[:minimum_wall]),
              protected_interference: Enum.any?(protected, fn {_, overlap} -> overlap > 0 end)
            ],
            do: reason

      {:ok,
       %{
         shape: remaining,
         removed: removed,
         envelope: envelope,
         direction: direction,
         distance: distance,
         parts: parts,
         removed_volume_mm3: volume,
         minimum_floor: floor,
         minimum_wall: wall,
         protected: protected,
         violations: violations
       }}
    end
  end

  defp validate(opts) do
    rules =
      [
        draft: &Envelope.draft?/1,
        minimum_floor: &Options.nonnegative?/1,
        minimum_wall: &Options.nonnegative?/1,
        protected: &(is_map(&1) and not is_struct(&1))
      ] ++ (@options -- [:draft, :minimum_floor, :minimum_wall, :protected])

    with :ok <- Options.check(opts, rules) do
      if Keyword.has_key?(opts, :direction) and Keyword.has_key?(opts, :removal_direction),
        do: Options.conflict(:removal_direction),
        else: :ok
    end
  end

  defp below?(_, nil), do: false
  defp below?(nil, required), do: required > 0
  defp below?(gap, required), do: gap + @linear < required

  defp opening(stock, :top) do
    with {:ok, {_, height}} <- Geometry.span(stock, {0, 0, 1}),
         do: {:ok, %{normal: {0, 0, 1}, height: height}}
  end

  defp opening(stock, %Plane{} = plane) do
    with {:ok, frame} <- Plane.frame(plane),
         {:ok, {_, height}} <- Geometry.span(stock, frame.n),
         true <- abs(Plane.dot(frame.origin, frame.n) - height) <= @linear do
      {:ok, %{normal: frame.n, height: height}}
    else
      false -> {:error, :invalid_opening}
      error -> error
    end
  end

  defp opening(_, _), do: {:error, :invalid_opening}

  defp direction(options, normal) do
    vector = Keyword.get(options, :direction, Keyword.get(options, :removal_direction, normal))

    with {:ok, unit} <- Envelope.direction(vector),
         true <- Plane.dot(unit, normal) > 0 do
      {:ok, unit}
    else
      _ -> {:error, :invalid_direction}
    end
  end

  defp travel(parts, opening, direction) do
    with {:ok, bottoms} <-
           Geometry.collect(parts, fn part ->
             with {:ok, {bottom, _}} <- Geometry.span(part.shape, opening.normal),
                  do: {:ok, bottom - part.clearance}
           end) do
      rise = opening.height - Enum.min(bottoms)

      if rise > @linear do
        # The trailing surface must clear the plane, including on an oblique pull.
        {:ok, (rise + 10 * @linear) / Plane.dot(direction, opening.normal)}
      else
        {:error, :pocket_misses_body}
      end
    end
  rescue
    ArithmeticError -> {:error, :numerical_failure}
  end

  defp removal(stock, cutter) do
    with {:ok, {shape, _} = removed} <- Boolean.common(stock, {cutter, :unknown}),
         {:ok, volume} <- OCEx.volume(shape) do
      if volume > 0, do: {:ok, removed, volume}, else: {:error, :pocket_misses_body}
    end
  end

  defp remainder(stock, cutter) do
    with {:ok, {shape, known}} <- Boolean.cut(stock, [{cutter, :unknown}]),
         {:ok, [_ | _]} <- OCEx.solids(shape),
         {:ok, shape} <- OCEx.clean(shape) do
      {:ok, {shape, known}}
    else
      {:ok, []} -> {:error, :empty_pocket_stock}
      error -> error
    end
  end

  defp margins(stock, opening, envelope, removed, options, mode) do
    with {:ok, faces} <- OCEx.faces(stock),
         {:ok, groups} <- Geometry.collect(faces, &classify(&1, opening)),
         boundaries = Enum.group_by(groups, &elem(&1, 0), &elem(&1, 1)),
         :ok <- mouth(envelope, Map.get(boundaries, :opening, [])),
         curved = Map.get(boundaries, :both, []),
         {:ok, floor} <-
           distance(
             removed,
             curved ++ Map.get(boundaries, :floor, []),
             mode == :inspect or options[:minimum_floor] != nil
           ),
         {:ok, wall} <-
           distance(
             removed,
             curved ++ Map.get(boundaries, :wall, []),
             mode == :inspect or options[:minimum_wall] != nil
           ) do
      {:ok, floor, wall}
    end
  end

  defp classify(face, opening) do
    with {:ok, info} <- OCEx.face_info(face) do
      kind =
        case info do
          %{type: :plane, normal: n, center: c} ->
            alignment = Plane.dot(n, opening.normal)

            cond do
              alignment > 1 - 1.0e-12 and
                  abs(Plane.dot(c, opening.normal) - opening.height) <= @linear ->
                :opening

              alignment < -1.0e-10 ->
                :floor

              true ->
                :wall
            end

          %{type: :cylinder, axis_direction: axis} ->
            if Geometry.norm(Smith.Inspection.RayTree.cross(axis, opening.normal)) < 1.0e-12,
              do: :wall,
              else: :both

          _ ->
            # A single curved face can turn from the underside into a wall.
            :both
        end

      {:ok, {kind, face}}
    end
  end

  defp mouth(_, []), do: {:error, :invalid_opening}

  # An internal void can split the removal without interrupting the tool path.
  defp mouth(envelope, faces) do
    with {:ok, cuts} <- OCEx.solids(envelope) do
      Enum.reduce_while(cuts, :ok, fn cut, :ok ->
        case open?(faces, cut) do
          {:ok, true} -> {:cont, :ok}
          {:ok, false} -> {:halt, {:error, :invalid_opening}}
          error -> {:halt, error}
        end
      end)
    end
  end

  # One face at a time, since the faces of touching solids can touch too.
  defp open?(faces, cut) do
    Enum.reduce_while(faces, {:ok, false}, fn face, _ ->
      with {:ok, shared} <- OCEx.common(face, cut), {:ok, area} <- OCEx.area(shared) do
        if area > 0, do: {:halt, {:ok, true}}, else: {:cont, {:ok, false}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp surface([face]), do: {:ok, face}
  defp surface(faces), do: OCEx.compound(faces)

  defp distance(_, _, false), do: {:ok, nil}
  defp distance(_, [], _), do: {:ok, nil}

  defp distance(removed, faces, true) do
    with {:ok, surface} <- surface(faces),
         {:ok, pair} <- OCEx.closest_points(removed, surface),
         do: {:ok, pair.distance}
  end

  defp protected(keep, _, _) when map_size(keep) == 0, do: {:ok, %{}}

  defp protected(keep, removed, eval) do
    with {:ok, parts} <- Envelope.prepare(keep, 0, eval),
         {:ok, entries} <-
           Geometry.collect(parts, fn part ->
             with {:ok, solid} <- Boolean.merged(part.shape),
                  {:ok, {shared, _}} <- Boolean.common(removed, solid),
                  {:ok, volume} <- OCEx.volume(shared),
                  do: {:ok, {part.name, volume}}
           end),
         do: {:ok, Map.new(entries)}
  end
end
