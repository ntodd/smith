defmodule Smith.Assembly.Kinematics do
  @moduledoc false
  # Rigid motion of an evaluated assembly as its joint coordinates change.
  # Every frame maps a point of the evaluated snapshot to its moved position.
  alias Smith.{Assembly, Geometry, Plane}
  alias Smith.Assembly.{Frame, Joint, MotionGraph}
  alias Smith.Inspection.Clearance

  @radian :math.pi() / 180

  def build(%Assembly.Result{} = result) do
    with {:ok, tree} <- MotionGraph.build(result),
         {:ok, members} <- Assembly.members(result) do
      active = for %{key: key} = m <- members, tree.members[key], do: {key, m.result}
      {:ok, %{result: result, tree: tree, members: active, links: [], groups: %{}}}
    end
  end

  # The same IDs as review poses: "pin" for one coordinate, "pin.angle" for several.
  def coordinate(kinematics, name) do
    with {:ok, path, key} <- split(name),
         {:ok, edge} <- fetch(kinematics, path),
         {:ok, key, value} <- value(edge.connection, key) do
      single = map_size(values(edge.connection)) == 1

      {:ok,
       %{
         id: if(single, do: path, else: "#{path}.#{key}"),
         joint: path,
         coordinate: key,
         value: value,
         limit: edge.connection.limits[key],
         unit: if(key == :offset, do: :mm, else: :degrees)
       }}
    end
  end

  def joint(kinematics, joint) do
    {:ok, %{connection: connection}} = fetch(kinematics, joint)
    for {key, value} <- values(connection), do: {key, value, connection.limits[key]}
  end

  defp split(name) do
    with nil <- Assembly.path_key(name),
         [path, key] when key in ["offset", "angle", "x", "y", "z"] <- suffix(name),
         path when path != nil <- Assembly.path_key(path) do
      {:ok, path, String.to_existing_atom(key)}
    else
      path when is_binary(path) -> {:ok, path, nil}
      _ -> {:error, :unknown_joint}
    end
  end

  # Any spelling of a path can end in a suffix: "pin.angle", :"pin.angle" or
  # [:stage, "pin.angle"].
  defp suffix(name) when is_binary(name), do: String.split(name, ".")
  defp suffix(name) when is_atom(name) and name != nil, do: suffix(Atom.to_string(name))

  defp suffix(name) when is_list(name) and length(name) > 0 do
    if Enum.all?(name, &(is_binary(&1) or (is_atom(&1) and &1 != nil))),
      do: name |> Enum.map_join("/", &to_string/1) |> suffix()
  end

  defp suffix(_), do: nil

  defp fetch(%{tree: tree, result: result}, path), do: MotionGraph.fetch(tree, result, path)

  defp value(connection, key) do
    case {values(connection), key} do
      {values, nil} when map_size(values) == 1 ->
        [{key, value}] = Map.to_list(values)
        {:ok, key, value}

      {values, nil} when map_size(values) > 1 ->
        {:error, :ambiguous_coordinate}

      {values, key} when is_map_key(values, key) ->
        {:ok, key, values[key]}

      _ ->
        {:error, :unsupported_joint_motion}
    end
  end

  defp values(%{kind: :ball, values: %{angles: {x, y, z}}}), do: %{x: x, y: y, z: z}
  defp values(connection), do: connection.values

  # Members between two moving joints form one rigid group, named by the joint
  # that carries it. Group nil is fixed to the world.
  def drive(kinematics, joints) do
    groups = MotionGraph.groups(kinematics.tree, joints)

    # Edges are ordered from the world outwards, so a parent precedes its children.
    links =
      for edge <- kinematics.tree.edges, MapSet.member?(joints, edge.path) do
        reverse = edge.parent == edge.source

        {from, to} =
          if reverse, do: {edge.source_frame, edge.frame}, else: {edge.frame, edge.source_frame}

        %{
          joint: edge.path,
          parent: groups[edge.parent],
          kind: edge.connection.kind,
          initial: values(edge.connection),
          reverse: reverse,
          from: from,
          inverse: Frame.inverse(to),
          axis: edge.frame,
          # The target frame moves with whichever side owns it.
          carrier: if(reverse, do: edge.path, else: groups[edge.parent])
        }
      end

    %{kinematics | links: links, groups: groups}
  end

  def group(kinematics, member), do: Map.fetch!(kinematics.groups, member)

  # `pose` maps {joint, coordinate} to an absolute value; missing ones keep theirs.
  def frames(kinematics, pose) do
    Enum.reduce(kinematics.links, %{nil => Frame.identity()}, fn link, frames ->
      values = coordinates(link, pose)
      parent = Map.fetch!(frames, link.parent)

      # Avoid rounding a joint that has not moved through its own inverse.
      frame =
        if values == link.initial,
          do: parent,
          else: parent |> Frame.compose(link.from) |> Frame.compose(delta(link, values))

      Map.put(frames, link.joint, frame)
    end)
  end

  defp coordinates(link, pose),
    do: Map.new(link.initial, fn {key, v} -> {key, Map.get(pose, {link.joint, key}, v)} end)

  defp delta(link, values) do
    motion = Joint.frame(link.kind, native(link.kind, values))
    motion = if link.reverse, do: Frame.inverse(motion), else: motion
    Frame.compose(motion, link.inverse)
  end

  defp native(:ball, %{x: x, y: y, z: z}), do: %{angles: {x, y, z}}
  defp native(_, values), do: values

  # Position of group a in the frame of group b.
  def relative(frames, a, b), do: Frame.compose(Frame.inverse(frames[b]), frames[a])

  # Joints between two groups, from a to b, that `change` moves. An empty chain is
  # proof that the groups keep their relative pose; equal end poses are not.
  def chain(kinematics, a, b, change) do
    links = Map.new(kinematics.links, &{&1.joint, &1})
    up = ancestors(links, a)
    down = ancestors(links, b)
    shared = MapSet.intersection(MapSet.new(up), MapSet.new(down))
    apart = &Enum.reject(&1, fn joint -> MapSet.member?(shared, joint) end)

    for joint <- apart.(up) ++ Enum.reverse(apart.(down)),
        rates = Map.get(change, joint, %{}),
        Enum.any?(rates, fn {_, d} -> d != 0 end),
        do: Map.put(links[joint], :rates, rates)
  end

  defp ancestors(_, nil), do: []
  defp ancestors(links, joint), do: [joint | ancestors(links, links[joint].parent)]

  def translation?(chain),
    do:
      Enum.all?(chain, fn %{rates: r} -> Enum.all?(r, fn {k, d} -> k == :offset or d == 0 end) end)

  # How far rounding can move a point of these groups, in mm. It grows with the
  # distances that are added up, and with the angles that turn them.
  def rounding(kinematics, groups, poses) do
    by_joint = Map.new(kinematics.links, &{&1.joint, &1})
    {lengths, turns} = extent(by_joint, groups, poses)
    drift(lengths, turns)
  end

  defp drift(lengths, turns), do: 2.2e-16 * lengths * (4 + @radian * turns)

  # The lengths and the turns that add up in the joints that carry these groups.
  defp extent(by_joint, groups, poses) do
    links =
      for id <- groups |> Enum.flat_map(&ancestors(by_joint, &1)) |> Enum.uniq(), do: by_joint[id]

    furthest =
      for link <- links, {key, start} <- link.initial do
        {key,
         [start | for(pose <- poses, v = pose[{link.joint, key}], do: v)]
         |> Enum.map(&abs/1)
         |> Enum.max()}
      end

    {slides, turns} = Enum.split_with(furthest, fn {key, _} -> key == :offset end)

    origins =
      for link <- links, frame <- [link.from, link.inverse], do: Geometry.norm(frame.origin)

    total = fn values -> values |> Enum.map(&elem(&1, 1)) |> Enum.sum() end
    {Enum.sum(origins) + total.(slides), total.(turns)}
  end

  # Clearance bounds leave a margin of epsilon. Refuse a mechanism whose rounding could
  # use it up. `reach` is how far out a point is before it is placed: placing drops turns
  # below 1e-12 radians, which matters at 50 m. `parts` is 1 for the place of one part,
  # and 2 for how two of them relate, where both chains of joints count.
  def precise(kinematics, reach, poses, parts) do
    by_joint = Map.new(kinematics.links, &{&1.joint, &1})
    extents = for link <- kinematics.links, do: extent(by_joint, [link.joint], poses)
    {lengths, turns} = Enum.unzip([{0, 0} | extents])

    rounding =
      drift(reach + parts * Enum.max(lengths), parts * Enum.max(turns)) + 1.0e-12 * reach

    if rounding < Clearance.epsilon() / 2, do: :ok, else: {:error, :numerical_failure}
  end

  # Upper bound on how fast the distance between two bodies can change, in mm per
  # unit of phase progress. Material distance does not depend on the observer, so
  # watch from any link of the chain and add how fast each body can move there.
  def speed(chain, frames, a_corners, b_corners) do
    from_a = displacements(chain, frames, a_corners)
    from_b = chain |> Enum.reverse() |> displacements(frames, b_corners) |> Enum.reverse()
    Enum.zip_with(from_a, from_b, &(&1 + &2)) |> Enum.min()
  end

  # Joint by joint outwards from a body. A turn acts on the distance to its axis at
  # the start of the phase, plus whatever the joints before it can have added.
  defp displacements(chain, frames, corners) do
    Enum.scan(chain, 0.0, fn link, moved ->
      turn = link.rates |> Map.drop([:offset]) |> Enum.map(fn {_, d} -> abs(d) end) |> Enum.sum()
      slide = abs(Map.get(link.rates, :offset, 0))

      swing =
        if turn == 0,
          do: 0.0,
          else: turn * @radian * (reach(link, frames[link.carrier], corners) + moved)

      # A slide along the axis is perpendicular to the turn about it.
      moved + :math.sqrt(slide * slide + swing * swing)
    end)
    |> then(&[0.0 | &1])
  end

  # Distance to a point or a line is convex, so a corner of the box is farthest.
  defp reach(link, frame, corners) do
    axis = Frame.compose(frame, link.axis)

    corners
    |> Enum.map(fn corner ->
      offset = Plane.sub(corner, axis.origin)
      length = Geometry.norm(offset)

      distance =
        if link.kind == :ball,
          do: length,
          else: Geometry.norm(Smith.Inspection.RayTree.cross(offset, axis.n))

      # Near the axis, cancellation costs precision relative to the offset.
      distance + 1.0e-12 * length
    end)
    |> Enum.max()
  end

  def reach(boxes),
    do: for(box <- boxes, corner <- corners(box), do: Geometry.norm(corner)) |> Enum.max()

  def corners({{lx, ly, lz}, {hx, hy, hz}}),
    do: for(x <- [lx, hx], y <- [ly, hy], z <- [lz, hz], do: {x, y, z})

  def box(points) do
    [xs, ys, zs] = for i <- 0..2, do: Enum.map(points, &elem(&1, i))
    {{Enum.min(xs), Enum.min(ys), Enum.min(zs)}, {Enum.max(xs), Enum.max(ys), Enum.max(zs)}}
  end

  def point(frame, {x, y, z}) do
    frame.origin
    |> Plane.add(Plane.scale(frame.u, x))
    |> Plane.add(Plane.scale(frame.v, y))
    |> Plane.add(Plane.scale(frame.n, z))
  end
end
