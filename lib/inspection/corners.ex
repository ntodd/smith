defmodule Smith.Inspection.Corners do
  @moduledoc false
  import Smith.Plane, only: [dot: 2, sub: 2, scale: 2]

  @edge_tolerance 1.0e-7

  # A short oblique chord may just clip an exterior corner. Classify the
  # whole connected planar patches: source and exit triangles need not touch.
  def tag(triangles) do
    indexed = Enum.with_index(triangles, fn t, index -> Map.put(t, :index, index) end)
    # Watertight, consistently wound input has exactly one reversed use.
    edges =
      for t <- indexed, {a, b} <- [{t.a, t.b}, {t.b, t.c}, {t.c, t.a}], into: %{}, do: {{a, b}, t}

    {flat, convex} =
      for {{a, b}, t} <- edges, a < b, reduce: {%{}, []} do
        {flat, convex} ->
          s = Map.fetch!(edges, {b, a})

          cond do
            dot(t.normal, s.normal) >= 1 - 1.0e-12 ->
              {connect(flat, t.index, s.index), convex}

            behind?(t, s) and behind?(s, t) ->
              edge = sub(b, a)
              length = :math.sqrt(dot(edge, edge))
              segment = {a, scale(edge, 1 / length), length}
              {flat, [{t.index, s.index, segment} | convex]}

            true ->
              {flat, convex}
          end
      end

    labels = Enum.reduce(indexed, %{}, fn t, acc -> label([t.index], t.index, flat, acc) end)

    neighbors =
      for {a, b, segment} <- convex,
          {from, to} <- [{labels[a], labels[b]}, {labels[b], labels[a]}],
          reduce: %{} do
        acc -> Map.update(acc, from, [{to, segment}], &[{to, segment} | &1])
      end

    for t <- indexed do
      patch = labels[t.index]
      Map.merge(t, %{patch: patch, corners: Map.get(neighbors, patch, [])})
    end
  end

  # The same patches may meet along only part of their common line.
  # Feature rays need not be perpendicular to it, so test *both* endpoints
  # against the same finite segment.
  def along_edge?(source, exit, origin, point) do
    Enum.any?(source.corners, fn {neighbor, segment} ->
      neighbor == exit.patch and projects_onto?(origin, segment) and
        projects_onto?(point, segment)
    end)
  end

  defp projects_onto?(p, {start, direction, length}) do
    offset = dot(sub(p, start), direction)
    offset >= -@edge_tolerance and offset <= length + @edge_tolerance
  end

  defp behind?(t, s), do: dot(t.normal, sub(s.center, t.a)) < -1.0e-10

  defp connect(adj, a, b) do
    adj |> Map.update(a, [b], &[b | &1]) |> Map.update(b, [a], &[a | &1])
  end

  defp label([], _, _, labels), do: labels

  defp label([id | rest], root, flat, labels) do
    if Map.has_key?(labels, id) do
      label(rest, root, flat, labels)
    else
      label(Map.get(flat, id, []) ++ rest, root, flat, Map.put(labels, id, root))
    end
  end
end
