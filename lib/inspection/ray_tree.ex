defmodule Smith.Inspection.RayTree do
  @moduledoc false
  import Smith.Plane, only: [add: 2, sub: 2, dot: 2, scale: 2]

  # A median-split hierarchy avoids scanning the whole mesh for every sample.
  # A leaf stores triangles, an internal node stores two bounded children.
  def build(triangles) do
    bounds =
      for i <- 0..2 do
        coords = for t <- triangles, p <- [t.a, t.b, t.c], do: elem(p, i)
        Enum.min_max(coords)
      end

    if length(triangles) <= 8 do
      {bounds, triangles}
    else
      {{_, _}, axis} = bounds |> Enum.with_index() |> Enum.max_by(fn {{l, h}, _} -> h - l end)
      sorted = Enum.sort_by(triangles, &elem(&1.center, axis))
      {left, right} = Enum.split(sorted, div(length(sorted), 2))
      {bounds, {build(left), build(right)}}
    end
  end

  def first_hit(tree, source, origin, direction) do
    nearest(tree, source, origin, direction, nil)
  end

  defp nearest({bounds, node}, source, origin, direction, best) do
    if crosses?(bounds, origin, direction, 0, 0, if(best, do: elem(best, 0), else: :infinity)) do
      case node do
        {left, right} ->
          hit = nearest(left, source, origin, direction, best)
          nearest(right, source, origin, direction, hit)

        triangles ->
          Enum.reduce(triangles, best, fn t, acc ->
            if t == source, do: acc, else: hit(t, origin, direction, acc)
          end)
      end
    else
      best
    end
  end

  # Intersect the positive ray interval with each axis-aligned slab.
  defp crosses?([], _, _, _, _, _), do: true

  defp crosses?([{low, high} | rest], origin, direction, i, near, far) do
    p = elem(origin, i)
    d = elem(direction, i)

    if d == 0 do
      p >= low - 1.0e-9 and p <= high + 1.0e-9 and
        crosses?(rest, origin, direction, i + 1, near, far)
    else
      a = (low - p - 1.0e-9) / d
      b = (high - p + 1.0e-9) / d
      near = max(near, min(a, b))
      far = min(far, max(a, b))
      near <= far and crosses?(rest, origin, direction, i + 1, near, far)
    end
  end

  # Intersect the plane, then test the point against the three directed edges.
  # Take the first material boundary even if it is too oblique to measure.
  defp hit(t, origin, direction, best) do
    cosine = dot(direction, t.normal)

    with true <- abs(cosine) > 1.0e-12,
         distance = dot(sub(t.a, origin), t.normal) / cosine,
         true <- distance > 0 and (is_nil(best) or distance < elem(best, 0)),
         point = add(origin, scale(direction, distance)),
         margin = -1.0e-9 * t.area2,
         true <- side(t.a, t.b, point, t.normal) >= margin,
         true <- side(t.b, t.c, point, t.normal) >= margin,
         true <- side(t.c, t.a, point, t.normal) >= margin do
      {distance, point, t.normal}
    else
      false -> best
    end
  end

  defp side(a, b, p, n), do: dot(cross(sub(b, a), sub(p, a)), n)

  def cross({a, b, c}, {x, y, z}), do: {b * z - c * y, c * x - a * z, a * y - b * x}
end
