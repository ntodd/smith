defmodule Smith.Inspection.Motion do
  @moduledoc false
  alias Smith.{Geometry, Plane}
  import Smith.Inspection.RayTree, only: [cross: 2]

  def new(shape, opts) do
    cond do
      Geometry.options(opts, [:direction, :distance]) and is_number(opts[:distance]) and
          opts[:distance] > 0 ->
        with {:ok, direction} <- unit(opts[:direction]) do
          {:ok,
           %{
             unit: :mm,
             length: opts[:distance],
             speed: 1.0,
             direction: direction,
             distance: opts[:distance]
           }}
        end

      Geometry.options(opts, [:axis, :origin, :angle]) and Geometry.point?(opts[:origin]) and
        is_number(opts[:angle]) and opts[:angle] != 0 ->
        with {:ok, axis} <- unit(opts[:axis]),
             {:ok, bounds} <- OCEx.Internal.envelope(shape) do
          {:ok,
           %{
             unit: :degrees,
             length: abs(opts[:angle]),
             speed: angular_speed(bounds, opts[:origin], axis),
             axis: axis,
             origin: opts[:origin],
             angle: opts[:angle]
           }}
        end

      true ->
        {:error, :invalid_options}
    end
  end

  def place(shape, _, at) when at == 0, do: {:ok, shape}

  def place(shape, %{direction: direction}, at) when is_number(at) and at > 0,
    do: OCEx.translate(shape, Plane.scale(direction, at))

  def place(shape, %{origin: origin, axis: axis, angle: angle}, at) when is_number(at) and at > 0,
    do: OCEx.rotate(shape, origin, axis, if(angle < 0, do: -at, else: at))

  def place(_, _, _), do: {:error, :invalid_options}

  defp unit({x, y, z}) when is_number(x) and is_number(y) and is_number(z) do
    size = max(abs(x), max(abs(y), abs(z)))

    if size > 0 do
      # Scale before squaring so the norm cannot overflow or underflow.
      vector = {x / size, y / size, z / size}
      {:ok, Plane.scale(vector, 1 / Geometry.norm(vector))}
    else
      {:error, :invalid_options}
    end
  end

  defp unit(_), do: {:error, :invalid_options}

  defp angular_speed({{lx, ly, lz}, {hx, hy, hz}}, origin, axis) do
    # Distance to a line is convex, so a bounding-box corner attains the maximum.
    radius =
      for x <- [lx, hx], y <- [ly, hy], z <- [lz, hz], reduce: 0.0 do
        maximum ->
          offset = Plane.sub({x, y, z}, origin)
          distance = Geometry.norm(cross(offset, axis))
          # Near the axis, cross-product cancellation costs precision relative to the offset.
          max(maximum, distance + 1.0e-12 * Geometry.norm(offset))
      end

    radius * (:math.pi() / 180)
  end
end
