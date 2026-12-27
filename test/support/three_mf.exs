defmodule Smith.Test.ThreeMF do
  import ExUnit.Assertions

  # Reuse the bounded, entity-safe XML parser for small test documents.
  def model_xml(path) do
    {:ok, files} = :zip.extract(File.read!(path), [:memory])
    data = Map.fetch!(Map.new(files), ~c"3D/3dmodel.model")
    xml = Regex.replace(~r/\A<\?xml[^>]*>/, data, "")
    {:ok, %{children: [model]}} = Smith.SVG.XML.parse("<svg>" <> xml <> "</svg>")
    assert model.name == "model"
    model
  end

  def children(node, name), do: Enum.filter(node.children, &(&1.name == name))

  def one(node, name) do
    [item] = children(node, name)
    item
  end

  def numbers(str), do: for(s <- String.split(str), do: elem(Float.parse(s), 0))

  def read_mesh(mesh, transform) do
    [a, b, c, d, e, f, g, h, i, j, k, l] = numbers(transform)

    vertices =
      for v <- one(mesh, "vertices").children do
        [x, y, z] = for key <- ~w(x y z), do: elem(Float.parse(v.attrs[key]), 0)
        {a * x + d * y + g * z + j, b * x + e * y + h * z + k, c * x + f * y + i * z + l}
      end

    triangles =
      for t <- one(mesh, "triangles").children do
        List.to_tuple(for key <- ~w(v1 v2 v3), do: String.to_integer(t.attrs[key]))
      end

    %{vertices: vertices, triangles: triangles}
  end
end
