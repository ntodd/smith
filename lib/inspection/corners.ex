defmodule Smith.Inspection.Corners do
  @moduledoc false
  import Smith.Plane, only: [dot: 2, sub: 2]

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
              {flat, [{t.index, s.index} | convex]}

            true ->
              {flat, convex}
          end
      end

    labels = Enum.reduce(indexed, %{}, fn t, acc -> label([t.index], t.index, flat, acc) end)
    neighbors = Enum.reduce(convex, %{}, fn {a, b}, acc -> connect(acc, labels[a], labels[b]) end)

    for t <- indexed do
      patch = labels[t.index]
      Map.merge(t, %{patch: patch, corners: Map.get(neighbors, patch, [])})
    end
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
