defmodule Smith.Boolean do
  @moduledoc false
  # OCCT expects that no argument of a Boolean intersects itself, and does not report
  # one that does. The solids in a compound do when they overlap, and also when they
  # touch without sharing the boundary between them, as a pin does in its hole. The
  # result can then be any shape at all, and still pass as valid.
  #
  # So overlapping solids are refused, and touching ones are passed as separate arguments.
  #
  # Bodies and tools are `{shape, solids}`, where `solids` is what is known about them:
  #
  #   * `:unknown` - nothing yet
  #   * `:plain` - safe as one argument. The result of one native Boolean is plain too,
  #     because its solids share the boundary where they touch.
  #   * `:touching` - none overlap, but some may touch
  alias Smith.Geometry
  alias Smith.Inspection.TravelPath

  # The boxes include the tolerance of the shapes. This only absorbs rounding.
  @margin 1.0e-6

  @doc "Settles what is known about the solids, or fails if some overlap."
  def check({shape, :unknown}) do
    with {:ok, groups} <- groups(shape),
         pairs = pairs(groups),
         :ok <- distinct(pairs),
         {:ok, known} <- contact(shape, pairs),
         do: {:ok, {shape, known}}
  end

  def check(body), do: {:ok, body}

  @doc """
  Like `check/1`, but unites solids that overlap, so that a measurement counts their
  material once. Solids that only touch keep the wall between them. Loose faces and edges
  have no material, and go if they are in the way.
  """
  def merged(shape) do
    with {:error, reason} when reason in [:overlapping_solids, :wrong_shape_type] <-
           check({shape, :unknown}),
         {:ok, solids} <- solids(shape),
         {:ok, bodies} <- Enum.reduce(solids, {:ok, []}, &absorb/2),
         {:ok, shape} <- pack(Enum.map(bodies, &elem(&1, 0))),
         do: {:ok, {shape, :touching}}
  end

  # The bodies do not overlap each other. Unites the solid with those that it overlaps.
  defp absorb({solid, _} = new, {:ok, bodies}) do
    {near, rest} = Enum.split_with(bodies, &near?(new, &1))

    with {:ok, near} <-
           Geometry.collect(near, fn {body, _} = entry ->
             with {:ok, overlap?} <- overlap?(solid, body), do: {:ok, {entry, overlap?}}
           end),
         {:ok, body} <- unite([solid | for({{body, _}, true} <- near, do: body)]),
         {:ok, box} <- Geometry.envelope(body),
         do: {:ok, [{body, box} | for({entry, false} <- near, do: entry)] ++ rest}
  end

  defp absorb(_, error), do: error

  @doc "One safe argument for a body, without the walls between solids that touch."
  def united(body) do
    with {:ok, parts} <- arguments([body]), do: unite(parts)
  end

  defp unite([shape]), do: {:ok, shape}

  defp unite([first | rest]) do
    with {:ok, fused} <- OCEx.fuse_many(first, rest), do: OCEx.clean(fused)
  end

  def cut(body, tools) do
    with {:ok, body} <- check(body),
         {:ok, tools} <- arguments(tools),
         do: each(body, &native(:cut, &1, tools))
  end

  def fuse(body, tools) do
    with {:ok, [first | rest]} <- arguments([body | tools]),
         {:ok, shape} <- native(:fuse, first, rest),
         do: {:ok, {shape, :plain}}
  end

  def common({shape, _} = body, {other, _} = tool) do
    with {:ok, bodies} <- arguments([body]), {:ok, tools} <- arguments([tool]) do
      if match?({[_], [_]}, {bodies, tools}) or not (solid?(shape) and solid?(other)) do
        # A face or an edge on the wall between two solids would be in the results of both.
        with {:ok, body} <- unite(bodies),
             {:ok, tool} <- unite(tools),
             {:ok, shape} <- OCEx.common(body, tool),
             do: {:ok, {shape, :plain}}
      else
        pairs = for body <- bodies, tool <- tools, do: {body, tool}

        with {:ok, results} <- Geometry.collect(pairs, fn {a, b} -> OCEx.common(a, b) end),
             {:ok, shape} <- join(results),
             do: {:ok, {shape, :unknown}}
      end
    end
  end

  defp solid?(shape), do: TravelPath.validate(shape) == :ok

  @doc "Runs an operation that takes one body, on its solids separately if they touch."
  def each(body, fun) do
    with {:ok, {_, known} = body} <- check(body),
         {:ok, parts} <- parts(body),
         {:ok, results} <- Geometry.collect(parts, fun),
         {:ok, shape} <- join(results),
         do: {:ok, {shape, known}}
  end

  @doc "Cuts one solid from a body. Also returns the volume that it removes."
  def cut_removed(body, tool) do
    with {:ok, {_, known} = body} <- check(body),
         {:ok, parts} <- parts(body),
         {:ok, cuts} <-
           Geometry.collect(parts, fn part ->
             with {:ok, result, volume} <- OCEx.Internal.cut_removed(part, tool),
                  do: {:ok, {result, volume}}
           end),
         {results, volumes} = Enum.unzip(cuts),
         {:ok, shape} <- join(results),
         do: {:ok, {shape, known}, Enum.sum(volumes)}
  end

  # Every result is added whole, to keep the faces that its solids share.
  defp join([result]), do: {:ok, result}

  defp join(results) do
    with {:ok, faces} <- Geometry.collect(results, &OCEx.faces/1) do
      case for {result, [_ | _]} <- Enum.zip(results, faces), do: result do
        [] -> {:ok, hd(results)}
        pieces -> pack(pieces)
      end
    end
  end

  defp pack([shape]), do: {:ok, shape}
  defp pack(shapes), do: OCEx.compound(shapes)

  defp arguments(shapes) do
    with {:ok, lists} <-
           Geometry.collect(shapes, fn shape ->
             with {:ok, shape} <- check(shape), do: parts(shape)
           end),
         do: {:ok, Enum.concat(lists)}
  end

  defp native(operation, body, [tool]), do: apply(OCEx, operation, [body, tool])
  defp native(:cut, body, tools), do: OCEx.cut_many(body, tools)
  defp native(:fuse, body, tools), do: OCEx.fuse_many(body, tools)

  defp parts({shape, :plain}), do: {:ok, [shape]}
  defp parts({shape, :touching}), do: groups(shape)

  # The solids as few shapes that are each safe as one argument, because the boxes in one
  # are apart. All the pins in a plate make one, since a pin rarely touches the next pin.
  defp groups(shape) do
    with {:ok, solids} <- solids(shape) do
      case Enum.reduce(solids, [], &place/2) do
        [_, _ | _] = groups ->
          Geometry.collect(groups, fn group -> group |> Enum.map(&elem(&1, 0)) |> pack() end)

        _ ->
          {:ok, [shape]}
      end
    end
  end

  defp place(solid, []), do: [[solid]]

  defp place(solid, [group | rest]) do
    if Enum.any?(group, &near?(solid, &1)),
      do: [group | place(solid, rest)],
      else: [[solid | group] | rest]
  end

  # Only a compound can hold solids that OCCT has not compared with each other.
  defp solids(shape) do
    case OCEx.shape_type(shape) do
      {:ok, kind} when kind in [:compound, :compsolid] ->
        with {:ok, solids} <- OCEx.solids(shape) do
          Geometry.collect(solids, fn solid ->
            with {:ok, box} <- Geometry.envelope(solid), do: {:ok, {solid, box}}
          end)
        end

      {:ok, _} ->
        {:ok, []}

      error ->
        error
    end
  end

  defp near?({_, {a, b}}, {_, {c, d}}) do
    Enum.all?(0..2, fn i ->
      elem(a, i) <= elem(d, i) + @margin and elem(c, i) <= elem(b, i) + @margin
    end)
  end

  defp pairs([]), do: []
  defp pairs([first | rest]), do: Enum.map(rest, &{first, &1}) ++ pairs(rest)

  # A shape with loose faces or edges cannot be taken apart into its solids, so those
  # must have a gap between them.
  defp contact(_, []), do: {:ok, :plain}

  defp contact(shape, pairs) do
    case TravelPath.validate(shape) do
      :ok -> {:ok, :touching}
      {:error, :wrong_shape_type} = error -> if gaps?(pairs), do: {:ok, :plain}, else: error
      error -> error
    end
  end

  defp gaps?(pairs) do
    Enum.all?(pairs, fn {a, b} ->
      match?({:ok, %{distance: gap}} when gap > @margin, OCEx.closest_points(a, b))
    end)
  end

  defp distinct([]), do: :ok

  defp distinct([{a, b} | rest]) do
    with {:ok, overlap?} <- overlap?(a, b),
         do: if(overlap?, do: {:error, :overlapping_solids}, else: distinct(rest))
  end

  # Contact leaves faces, edges or nothing in common. Do not measure the volume instead: on
  # a turned shape that can take OCCT many seconds.
  defp overlap?(a, b) do
    with {:ok, common} <- OCEx.common(a, b),
         {:ok, solids} <- OCEx.solids(common),
         do: {:ok, solids != []}
  end
end
