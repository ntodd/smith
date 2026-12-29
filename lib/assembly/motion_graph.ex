defmodule Smith.Assembly.MotionGraph do
  @moduledoc false
  alias Smith.Assembly

  def build(%Assembly.Result{} = result) do
    if valid_configuration?(result), do: {:ok, graph(result)}, else: {:error, :revision_mismatch}
  end

  # A top-level connection can name an endpoint inside a stale child.
  defp valid_configuration?(result) do
    result.configuration == Assembly.Result.configuration(result) and
      Enum.all?(result.entries, &(&1.kind != :assembly or valid_configuration?(&1.result)))
  end

  defp graph(result) do
    tree = tree(result, "", true, %{graph: %{}, members: %{}})
    edges = orient(tree.graph, "", nil, [])

    joints =
      Enum.reduce(edges, %{}, fn
        %{path: nil}, joints -> joints
        edge, joints -> Map.update(joints, edge.path, edge, fn _ -> :ambiguous end)
      end)

    %{members: tree.members, edges: edges, joints: joints}
  end

  def fetch(tree, result, path) do
    case Map.fetch(tree.joints, path) do
      {:ok, :ambiguous} ->
        {:error, :ambiguous_joint}

      {:ok, edge} ->
        {:ok, edge}

      :error ->
        with {:ok, _} <- Assembly.fetch_joint(result, path), do: {:error, :unconnected_joint}
    end
  end

  # A selected edge starts a new rigid group; every other edge transmits its parent's motion.
  def groups(tree, paths) do
    Enum.reduce(tree.edges, %{"" => nil}, fn edge, groups ->
      group = if MapSet.member?(paths, edge.path), do: edge.path, else: groups[edge.parent]
      Map.put(groups, edge.child, group)
    end)
  end

  # A connection replaces the immediate owner's containment edge, even when
  # the source frame belongs to a leaf several levels below that owner.
  defp tree(result, parent, active, tree) do
    {tree, owners} =
      Enum.reduce(result.connections, {tree, MapSet.new()}, fn connection, {tree, owners} ->
        {:ok, source} = Assembly.fetch_joint(result, connection.from)
        {:ok, target} = Assembly.fetch_joint(result, connection.to)

        edge = %{
          path: join(parent, connection.from),
          source: join(parent, Enum.join(source.member, "/")),
          target: join(parent, Enum.join(target.member, "/")),
          connection: connection,
          source_frame: source.frame,
          frame: target.frame
        }

        {link(tree, edge.source, edge.target, edge), MapSet.put(owners, hd(source.member))}
      end)

    Enum.reduce(result.entries, tree, fn entry, tree ->
      key = join(parent, entry.key)
      active = active and Keyword.get(entry.options, :installed, true)
      tree = %{tree | members: Map.put(tree.members, key, active)}

      tree =
        if MapSet.member?(owners, entry.key),
          do: tree,
          else: link(tree, parent, key, %{path: nil})

      if entry.kind == :assembly, do: tree(entry.result, key, active, tree), else: tree
    end)
  end

  defp join("", key), do: key
  defp join(parent, key), do: parent <> "/" <> key

  defp link(tree, a, b, edge) do
    graph = Map.update(tree.graph, a, [{b, edge}], &[{b, edge} | &1])
    %{tree | graph: Map.update(graph, b, [{a, edge}], &[{a, edge} | &1])}
  end

  # Rooting at world rather than following source arrows handles a parent
  # attachment that anchors the nominally moving side of an inner joint.
  defp orient(graph, node, parent, edges) do
    Enum.reduce(Map.get(graph, node, []), edges, fn
      {^parent, _}, acc ->
        acc

      {child, edge}, acc ->
        directed = Map.merge(edge, %{parent: node, child: child})
        [directed | orient(graph, child, node, acc)]
    end)
  end
end
