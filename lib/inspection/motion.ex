defmodule Smith.Inspection.Motion do
  @moduledoc false
  alias Smith.{Geometry, Options, Plane}
  import Smith.Inspection.RayTree, only: [cross: 2]

  def new(shape, opts) do
    cond do
      Geometry.options(opts, [:direction, :distance]) and is_number(opts[:distance]) and
          opts[:distance] > 0 ->
        with {:ok, direction} <- Options.value(Geometry.unit(opts[:direction]), :direction) do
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
        with {:ok, axis} <- Options.value(Geometry.unit(opts[:axis]), :axis),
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
        Options.malformed()
    end
  end

  # The options that describe a path. Travel along two paths at once has no order,
  # so a rotation cannot join a translation; `Smith.Motion` coordinates several.
  def rules do
    [
      :direction,
      :axis,
      distance: &Options.positive?/1,
      origin: &Geometry.point?/1,
      angle: &(Options.number?(&1) and &1 != 0)
    ]
  end

  def required(opts) do
    linear = Enum.any?([:direction, :distance], &Keyword.has_key?(opts, &1))
    turn = Enum.find([:axis, :origin, :angle], &Keyword.has_key?(opts, &1))

    cond do
      linear and turn != nil -> Options.conflict(turn)
      turn != nil -> {:ok, [:axis, :origin, :angle]}
      true -> {:ok, [:direction, :distance]}
    end
  end

  def progress?(n), do: is_number(n) and n >= 0 and n <= 1

  # Exact ends, so a pose at the end of a path is the declared one.
  def progress(_, at) when at == 0, do: 0
  def progress(%{length: length}, at) when at == length, do: 1
  def progress(%{length: length}, at), do: at / length

  def place(shape, _, at) when at == 0, do: {:ok, shape}

  # Coordinated joints do not reduce to one direction or one axis.
  def place(shape, %{relative: relative}, at) when is_number(at) and at > 0,
    do: Plane.place(shape, relative.(at))

  def place(shape, %{direction: direction}, at) when is_number(at) and at > 0,
    do: OCEx.translate(shape, Plane.scale(direction, at))

  def place(shape, %{origin: origin, axis: axis, angle: angle}, at) when is_number(at) and at > 0,
    do: OCEx.rotate(shape, origin, axis, if(angle < 0, do: -at, else: at))

  def place(_, _, _), do: Options.invalid(:at)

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
