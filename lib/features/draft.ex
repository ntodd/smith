defmodule Smith.Features.Draft do
  @moduledoc false
  alias Smith.{Geometry, Plane}

  def expand(shape, _, angle) when angle == 0, do: {:ok, shape}

  def expand(shape, pull, angle) when is_number(angle) and angle > 0 and angle < 90 do
    with {:ok, solids} <- OCEx.solids(shape),
         {:ok, [head | tail]} <- Geometry.collect(solids, &expand_solid(&1, pull, angle)) do
      if tail == [], do: {:ok, head}, else: OCEx.fuse_many(head, tail)
    end
  end

  def expand(_, _, _), do: {:error, :invalid_options}

  defp expand_solid(solid, pull, angle) do
    with {:ok, faces} <- OCEx.faces(solid),
         {:ok, sides} <- Geometry.collect(faces, &side(&1, pull)),
         [_ | _] = walls <- Enum.reject(sides, &is_nil/1),
         {:ok, {bottom, _}} <- Geometry.span(solid, pull),
         origin = Plane.scale(pull, bottom),
         {:ok, wider} <- OCEx.draft(solid, walls, pull, -angle, origin, pull),
         {:ok, lost} <- OCEx.cut(solid, wider),
         {:ok, volume} <- OCEx.volume(lost),
         true <- volume <= 1.0e-9 do
      {:ok, wider}
    else
      [] -> {:error, :unsupported_draft_surface}
      false -> {:error, :draft_reduces_clearance}
      error -> error
    end
  end

  defp side(face, pull) do
    with {:ok, info} <- OCEx.face_info(face) do
      case info do
        %{type: :plane, normal: n} ->
          {:ok, if(abs(Plane.dot(n, pull)) < 1.0e-10, do: face)}

        %{type: :cylinder, axis_direction: axis} ->
          {:ok, if(abs(Plane.dot(axis, pull)) > 1 - 1.0e-12, do: face)}

        _ ->
          {:error, :unsupported_draft_surface}
      end
    end
  end
end
