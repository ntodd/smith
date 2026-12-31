defmodule Smith.CompoundBooleanPropertyTest do
  use ExUnit.Case, async: false
  use ExUnitProperties
  alias Smith.{Error, Plane}
  alias Smith.Inspection.RayTree

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  if @runs < 1, do: raise("SMITH_PROPERTY_RUNS must be positive")

  # Every solid is made of whole millimeter cells, so a set of cells gives the right
  # volume and center of any Boolean without asking the kernel.
  property "a Boolean on several solids matches a count of cells, or is refused" do
    check all(
            solids <- list_of(solid(), min_length: 1, max_length: 3),
            inserts <- list_of(boolean(), length: 3),
            tools <- list_of(block(1..6, -2..8), min_length: 1, max_length: 3),
            level <- integer(-1..9),
            motion <- motion(),
            max_runs: @runs
          ) do
      # An insert fills the opening of its solid and touches it on every side.
      parts =
        solids
        |> Enum.zip(inserts)
        |> Enum.flat_map(fn {{outer, inner}, insert?} ->
          if insert?, do: [{outer, inner}, {inner, nil}], else: [{outer, inner}]
        end)

      cells = Enum.map(parts, &cells/1)
      material = Enum.reduce(cells, &MapSet.union/2)
      body = parts |> Enum.map(&model/1) |> Smith.compound() |> move(motion)
      single = hd(tools)
      tool = move(model({single, nil}), motion)
      removed = cells({single, nil})
      batch = Enum.map(tools, &move(model({&1, nil}), motion))
      swept = tools |> Enum.map(&cells({&1, nil})) |> Enum.reduce(&MapSet.union/2)

      above = MapSet.filter(material, fn {_, _, z} -> z >= level end)

      cases = [
        {Smith.cut(body, tool), MapSet.difference(material, removed)},
        {Smith.cut(body, batch), MapSet.difference(material, swept)},
        {Smith.cut(tool, body), MapSet.difference(removed, material)},
        {Smith.common(body, tool), MapSet.intersection(material, removed)},
        {Smith.common(tool, body), MapSet.intersection(material, removed)},
        {Smith.fuse(body, tool), MapSet.union(material, removed)},
        {Smith.fuse(body, batch), MapSet.union(material, swept)},
        {Smith.fuse(tool, body), MapSet.union(material, removed)},
        {Smith.split(body, plane(level, motion), keep: :positive), above}
      ]

      overlap? = MapSet.size(material) < cells |> Enum.map(&MapSet.size/1) |> Enum.sum()

      for {recipe, expected} <- cases do
        if overlap? do
          assert {:error, %Error{reason: :overlapping_solids}} = Smith.evaluate(recipe)
        else
          assert {:ok, result} = Smith.evaluate(recipe)
          assert {:ok, true} = OCEx.valid?(result.shape)
          assert_cells(result.shape, expected, motion)
        end
      end

      # A section between two layers has the faces of both, and each point only once.
      unless overlap? do
        columns = for {x, y, z} <- material, z in [level - 1, level], uniq: true, do: {x, y}
        assert {:ok, faces} = body |> Smith.section(plane(level, motion)) |> Smith.evaluate()
        assert {:ok, area} = OCEx.area(faces.shape)
        assert_in_delta area, length(columns), 1.0e-5
      end
    end
  end

  # A box with a cavity, a blind pocket or a through hole, or with a box beside it. That
  # one removes nothing, and as an insert it touches one side.
  defp solid do
    gen all({{x, y, z}, {w, d, h}} = outer <- block(3..6, 0..8), opening <- integer(0..3)) do
      inner =
        case opening do
          0 -> nil
          1 -> {{x + 1, y + 1, z + 1}, {w - 2, d - 2, h - 2}}
          2 -> {{x + 1, y + 1, z + 1}, {w - 2, d - 2, h - 1}}
          3 -> {{x + 1, y + 1, z}, {w - 2, d - 2, h}}
        end

      {outer, inner || {{x + w, y, z}, {1, d, h}}}
    end
  end

  defp block(size, position) do
    tuple(
      {tuple({integer(position), integer(position), integer(position)}),
       tuple({integer(size), integer(size), integer(size)})}
    )
  end

  defp motion do
    tuple({
      tuple({integer(-9..9), integer(-9..9), integer(-9..9)}),
      member_of([0, 90, 180, 17, 45.5]),
      boolean()
    })
  end

  defp move(model, {vector, degrees, mirrored?}) do
    model = model |> Smith.translate(vector) |> Smith.rotate({1, 2, 3}, degrees)
    if mirrored?, do: Smith.mirror(model, :xy), else: model
  end

  # Where `move/2` carries a point.
  defp place(point, {vector, degrees, mirrored?}) do
    {x, y, z} = point |> Plane.add(vector) |> turn(degrees)
    {x, y, if(mirrored?, do: -z, else: z)}
  end

  defp plane(level, {_, degrees, mirrored?} = motion) do
    still = {{0, 0, 0}, degrees, mirrored?}

    Plane.new(
      origin: place({0, 0, level}, motion),
      normal: place({0, 0, 1}, still),
      x_direction: place({1, 0, 0}, still)
    )
  end

  # Every face is flat, so the mesh has exactly the shape of the solids.
  defp assert_cells(shape, cells, motion) do
    assert {:ok, mesh} = OCEx.mesh(shape, 0.1, 0.5)
    points = List.to_tuple(mesh.vertices)

    {volume, moment} =
      Enum.reduce(mesh.triangles, {0, {0, 0, 0}}, fn {i, j, k}, {volume, moment} ->
        [a, b, c] = for index <- [i, j, k], do: elem(points, index)
        part = Plane.dot(a, RayTree.cross(b, c)) / 6
        middle = a |> Plane.add(b) |> Plane.add(c) |> Plane.scale(part / 4)
        {volume + part, Plane.add(moment, middle)}
      end)

    count = MapSet.size(cells)
    assert_in_delta volume, count, 1.0e-6

    if count > 0 do
      total = Enum.reduce(cells, {0, 0, 0}, &Plane.add/2)
      center = total |> Plane.scale(1 / count) |> Plane.add({0.5, 0.5, 0.5}) |> place(motion)
      off = moment |> Plane.scale(1 / volume) |> Plane.add(Plane.scale(center, -1))
      assert_in_delta Plane.dot(off, off), 0, 1.0e-9
    end
  end

  # Rodrigues' rotation about {1, 2, 3}, the axis in `move/2`.
  defp turn(point, degrees) do
    axis = Plane.scale({1, 2, 3}, 1 / :math.sqrt(14))
    angle = degrees * :math.pi() / 180
    {c, s} = {:math.cos(angle), :math.sin(angle)}
    along = Plane.scale(axis, Plane.dot(axis, point) * (1 - c))
    across = Plane.scale(RayTree.cross(axis, point), s)
    point |> Plane.scale(c) |> Plane.add(across) |> Plane.add(along)
  end

  defp model({{position, {w, d, h}}, nil}), do: Smith.box(w, d, h, at: position)

  defp model({outer, inner}), do: Smith.cut(model({outer, nil}), model({inner, nil}))

  defp cells({{{x, y, z}, {w, d, h}}, nil}) do
    for i <- x..(x + w - 1),
        j <- y..(y + d - 1),
        k <- z..(z + h - 1),
        into: MapSet.new(),
        do: {i, j, k}
  end

  defp cells({outer, inner}), do: MapSet.difference(cells({outer, nil}), cells({inner, nil}))
end
