defmodule Smith.Inspection.Clearance do
  @moduledoc false
  alias Smith.{Geometry, Options, Part}
  alias Smith.Inspection.TravelPath

  # OCCT's linear confusion, independent of any design allowance.
  @epsilon 1.0e-7

  def epsilon, do: @epsilon

  # Unite overlapping members only when the bodies are close enough to interact.
  def between(a, b) do
    with :ok <- solids(a.shape),
         :ok <- solids(b.shape),
         {:ok, box_a} <- OCEx.Internal.envelope(a.shape),
         {:ok, box_b} <- OCEx.Internal.envelope(b.shape) do
      gap = separation(box_a, box_b)

      if gap > @epsilon do
        measure(a.shape, b.shape, gap)
      else
        with {:ok, {a, solid_a}} <- united(a),
             {:ok, {b, solid_b}} <- united(b),
             do: measure(a, b, gap, {solid_a, solid_b})
      end
    end
  end

  # Uniting keeps only solids. Loose edges and faces have no material to overlap, but
  # must still count for the distance, as they do for bodies that are further apart.
  defp united(body) do
    with {:error, :wrong_shape_type} <- TravelPath.validate(body.shape),
         {:ok, solids} <- OCEx.solids(body.shape),
         {:ok, shape} <- OCEx.compound(solids),
         {:ok, solid} <- Part.region_solid(%{body | shape: shape}) do
      {:ok, {body.shape, solid.shape}}
    else
      :ok -> with {:ok, solid} <- Part.region_solid(body), do: {:ok, {solid.shape, solid.shape}}
      error -> error
    end
  end

  # `gap` is a proven lower bound on the distance. A positive one rules out overlap.
  def measure(a, b, gap), do: measure(a, b, gap, {a, b})

  defp measure(a, b, gap, _) when gap > @epsilon do
    with {:ok, nearest} <- OCEx.closest_points(a, b), do: {:ok, nearest, 0.0, nil}
  end

  # Compound boundary distance can miss containment. A common vertex is
  # a material witness on both bodies, even with no boundary crossing.
  defp measure(a, b, _, {solid_a, solid_b}) do
    with {:ok, common} <- OCEx.common(solid_a, solid_b),
         {:ok, volume} <- OCEx.volume(common) do
      if volume > 0 do
        with {:ok, bounds} <- OCEx.bounds(common),
             {:ok, [vertex | _]} <- OCEx.vertices(common),
             {:ok, point} <- OCEx.point(vertex) do
          {:ok, %{distance: 0.0, point_a: point, point_b: point}, volume, bounds}
        else
          {:ok, []} -> {:error, :empty_shape}
          error -> error
        end
      else
        with {:ok, nearest} <- OCEx.closest_points(a, b), do: {:ok, nearest, 0.0, nil}
      end
    end
  end

  def separation({lo, hi}, {u, v}) do
    Enum.reduce(0..2, 0.0, fn i, sum ->
      d = max(0, max(elem(lo, i) - elem(v, i), elem(u, i) - elem(hi, i)))
      sum + d * d
    end)
    |> :math.sqrt()
  end

  def query(a, opts) do
    with :ok <- Options.check(opts, [:against], [:against]),
         b = opts[:against],
         {:ok, a} <- Geometry.result(a),
         {:ok, b} <- Geometry.result(b),
         {:ok, nearest, volume, bounds} <- between(a, b) do
      {:ok,
       %{
         kind: :clearance,
         measured: nearest.distance,
         unit: :mm,
         point_a: nearest.point_a,
         point_b: nearest.point_b,
         interference_mm3: volume,
         bounds: bounds,
         revisions: {a.revision, b.revision}
       }}
    end
  end

  defp solids(shape) do
    case OCEx.solids(shape) do
      {:ok, [_ | _]} -> :ok
      {:ok, []} -> {:error, :wrong_shape_type}
      error -> error
    end
  end
end
