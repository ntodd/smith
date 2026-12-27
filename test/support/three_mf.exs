defmodule Smith.Test.ThreeMF do
  import ExUnit.Assertions

  @model_relation "http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"
  @package "http://schemas.openxmlformats.org/package/2006"

  # Follow the package relationship as a reader would. A model left at a
  # familiar path means little if the package points to a different entry.
  def model_xml(path) do
    {:ok, entries} = :zip.extract(File.read!(path), [:memory])
    files = Map.new(entries, fn {name, data} -> {List.to_string(name), data} end)
    assert map_size(files) == length(entries)
    types = xml(files, "[Content_Types].xml", "Types", @package <> "/content-types")
    rels = xml(files, "_rels/.rels", "Relationships", @package <> "/relationships")

    assert content_type(types, "_rels/.rels") ==
             "application/vnd.openxmlformats-package.relationships+xml"

    [link] = Enum.filter(children(rels, "Relationship"), &(&1.attrs["Type"] == @model_relation))
    assert link.attrs["TargetMode"] in [nil, "Internal"]
    assert link.attrs["Id"] not in [nil, ""]
    target = String.replace_prefix(link.attrs["Target"], "/", "")
    refute Enum.any?(String.split(target, "/"), &(&1 in ["", ".", ".."]))
    assert content_type(types, target) == "application/vnd.ms-package.3dmanufacturing-3dmodel+xml"
    xml(files, target, "model", "http://schemas.microsoft.com/3dmanufacturing/core/2015/02")
  end

  defp content_type(types, name) do
    overrides = Enum.filter(children(types, "Override"), &(&1.attrs["PartName"] == "/" <> name))

    case overrides do
      [entry] ->
        entry.attrs["ContentType"]

      [] ->
        extension = List.last(String.split(name, "."))
        [entry] = Enum.filter(children(types, "Default"), &(&1.attrs["Extension"] == extension))
        entry.attrs["ContentType"]
    end
  end

  # Reuse the bounded, entity-safe XML parser for small test documents.
  defp xml(files, path, name, namespace) do
    assert Map.has_key?(files, path)
    xml = Regex.replace(~r/\A<\?xml[^>]*>/, files[path], "")
    {:ok, %{children: [root]}} = Smith.SVG.XML.parse("<svg>" <> xml <> "</svg>")
    assert root.name == name
    assert root.attrs["xmlns"] == namespace
    root
  end

  def children(node, name), do: Enum.filter(node.children, &(&1.name == name))

  def one(node, name) do
    [item] = children(node, name)
    item
  end

  defp coordinate(str) do
    {value, ""} = Float.parse(str)
    value
  end

  def numbers(str), do: Enum.map(String.split(str), &coordinate/1)

  def read_mesh(mesh, transform \\ "1 0 0 0 1 0 0 0 1 0 0 0") do
    [a, b, c, d, e, f, g, h, i, j, k, l] = numbers(transform)

    vertices =
      for v <- one(mesh, "vertices").children do
        [x, y, z] = for key <- ~w(x y z), do: coordinate(v.attrs[key])
        {a * x + d * y + g * z + j, b * x + e * y + h * z + k, c * x + f * y + i * z + l}
      end

    triangles =
      for t <- one(mesh, "triangles").children do
        List.to_tuple(for key <- ~w(v1 v2 v3), do: String.to_integer(t.attrs[key]))
      end

    %{vertices: vertices, triangles: triangles}
  end
end
