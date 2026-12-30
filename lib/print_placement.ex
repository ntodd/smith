defmodule Smith.PrintPlacement do
  @moduledoc """
  Resolves the same rigid transform for manufacturing checks and printable exports.
  A build direction is expressed in the finished model's frame. Its positive
  axis points away from the bed. The corresponding rotation carries it to +Z.
  """
  alias Smith.{Geometry, Options, Plane}
  alias Smith.Assembly.Frame
  @type point :: OCEx.point3()
  @type t :: %{rotation: {point(), number()} | nil, offset: point(), on_bed: boolean()}
  @keys ~w(build_direction print_rotation print_offset on_bed)a
  @rules [
    :build_direction,
    :print_rotation,
    print_offset: &Geometry.point?/1,
    on_bed: &is_boolean/1
  ]

  @doc """
  Places a native shape as for `Smith.export/3`. Choose `:build_direction` or
  `:print_rotation`, and either `on_bed: true` or a manual `:print_offset`.
  Placement is identity by default. Options that cannot be
  combined return a `Smith.Error` naming the second one.
  """
  @spec resolve(OCEx.Shape.t(), keyword()) :: {:ok, OCEx.Shape.t(), t()} | {:error, term()}
  def resolve(shape, opts), do: shape |> settle(opts) |> Options.label(:print_placement)

  @doc false
  def settle(shape, opts) do
    with {:ok, rotation, bed} <- settings(opts),
         {:ok, rotated} <- rotate(shape, rotation),
         {:ok, offset} <- offset(rotated, bed, opts),
         {:ok, printed} <- OCEx.translate(rotated, offset) do
      {:ok, printed, %{rotation: rotation, offset: offset, on_bed: bed}}
    end
  end

  # The geometry-free part of `settle/2`, for options held until export.
  @doc false
  def check(opts), do: with({:ok, _, _} <- settings(opts), do: :ok)

  defp settings(opts) do
    with :ok <- Options.check(opts, @rules),
         {:ok, rotation} <- rotation(opts) do
      bed = Keyword.get(opts, :on_bed, false)

      if bed and Keyword.has_key?(opts, :print_offset),
        do: Options.conflict(:print_offset),
        else: {:ok, rotation, bed}
    end
  end

  @doc false
  def options(opts), do: Keyword.take(opts, @keys)

  @doc false
  def inspection_options(opts) do
    options(opts) |> Keyword.put_new(:on_bed, not Keyword.has_key?(opts, :print_offset))
  end

  @doc false
  def place(shape, placement) do
    with {:ok, rotated} <- rotate(shape, placement.rotation),
         do: OCEx.translate(rotated, placement.offset)
  end

  @doc "Returns the unit build direction in the original model frame."
  @spec up(t()) :: point()
  def up(placement), do: unrotate(placement, {0, 0, 1})

  @doc "Maps an original model point to the exported print coordinates."
  @spec point(t(), point()) :: point()
  def point(placement, p), do: Plane.add(rotate_vector(placement.rotation, p), placement.offset)

  @doc "Maps an exported point back to its original model coordinates."
  @spec unplace(t(), point()) :: point()
  def unplace(placement, p), do: unrotate(placement, Plane.sub(p, placement.offset))

  @doc "Maps a direction from print space to the model frame, ignoring translation."
  @spec unrotate(t(), point()) :: point()
  def unrotate(%{rotation: nil}, v), do: v
  def unrotate(%{rotation: {axis, angle}}, v), do: rotate_vector({axis, -angle}, v)

  defp rotate_vector(nil, v), do: v

  defp rotate_vector(rotation, {x, y, z}) do
    f = Frame.placement(rotation: rotation)
    Plane.add(Plane.add(Plane.scale(f.u, x), Plane.scale(f.v, y)), Plane.scale(f.n, z))
  end

  defp rotation(opts) do
    case {Keyword.fetch(opts, :build_direction), Keyword.fetch(opts, :print_rotation)} do
      {:error, :error} ->
        {:ok, nil}

      {:error, {:ok, nil}} ->
        {:ok, nil}

      {:error, {:ok, {axis, degrees}}} ->
        with :ok <- Options.ensure(Options.number?(degrees), :print_rotation),
             {:ok, n} <- Options.value(Geometry.unit(axis), :print_rotation),
             do: {:ok, {n, degrees}}

      {{:ok, direction}, :error} ->
        with {:ok, {x, y, z}} <- Options.value(Geometry.unit(direction), :build_direction) do
          r = :math.sqrt(x * x + y * y)

          cond do
            r == 0 and z > 0 -> {:ok, nil}
            r == 0 -> {:ok, {{1, 0, 0}, 180}}
            true -> {:ok, {{y / r, -x / r, 0}, :math.atan2(r, z) * 180 / :math.pi()}}
          end
        end

      {{:ok, _}, {:ok, _}} ->
        Options.conflict(:print_rotation)

      _ ->
        Options.invalid(:print_rotation)
    end
  end

  defp rotate(shape, nil), do: {:ok, shape}
  defp rotate(shape, {axis, degrees}), do: OCEx.rotate(shape, {0, 0, 0}, axis, degrees)

  defp offset(shape, true, _) do
    with {:ok, {{lx, ly, lz}, {hx, hy, _}}} <- OCEx.bounds(shape),
         do: {:ok, {-(lx + hx) / 2, -(ly + hy) / 2, -lz}}
  end

  defp offset(_, false, opts), do: {:ok, Keyword.get(opts, :print_offset, {0, 0, 0})}
end
