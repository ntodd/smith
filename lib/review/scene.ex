defmodule Smith.Review.Scene do
  @moduledoc false
  alias Smith.{Assembly, Geometry, Material, Part}
  alias Smith.Assembly.Frame

  @palette [[80, 147, 188], [66, 172, 158], [235, 166, 85], [117, 132, 165], [173, 141, 186]]

  def build(result, opts) do
    {name, leaves} = members(result, opts)

    with :ok <- validate_instances(leaves),
         {:ok, meshes} <- meshes(leaves, Keyword.take(opts, [:tolerance, :angular_tolerance])) do
      items = Enum.with_index(leaves, &item/2)

      {:ok,
       %{
         revision: result.revision,
         name: name,
         items: items,
         meshes: meshes,
         assembly: is_struct(result, Assembly.Result)
       }}
    end
  end

  defp validate_instances(leaves) do
    if Enum.all?(leaves, &(&1.instance == {&1.local, &1.pose, &1.result})),
      do: :ok,
      else: {:error, :revision_mismatch}
  end

  defp members(%Assembly.Result{} = assembly, opts) do
    {:ok, leaves} = Assembly.members(assembly)

    visible =
      Enum.filter(leaves, fn leaf ->
        (leaf.kind == :part or opts[:references] == true) and
          (opts[:installed_only] != true or leaf.installed)
      end)

    {to_string(assembly.name), visible}
  end

  defp members(%Part.Result{} = part, _) do
    regions =
      for region <- part.regions do
        leaf(region.name, region.result) |> Map.put(:material, region.material)
      end

    {part.name, regions}
  end

  defp members(result, _), do: {"Model", [leaf("Model", result)]}

  defp leaf(name, result) do
    %{
      key: name,
      kind: :part,
      pose: Frame.identity(),
      installed: true,
      enabled: true,
      local: result,
      result: result,
      instance: {result, Frame.identity(), result},
      options: [display_offset: {0, 0, 0}, exploded_offset: {0, 0, 0}]
    }
  end

  defp item(leaf, index) do
    color =
      case leaf do
        %{material: material} -> Tuple.to_list(Material.rgb(material))
        %{kind: :reference} -> [149, 160, 174]
        _ -> Enum.at(@palette, rem(index, length(@palette)))
      end

    %{
      key: leaf.key,
      kind: leaf.kind,
      installed: leaf.installed,
      enabled: leaf.enabled,
      mesh: leaf.local.revision,
      revision: leaf.result.revision,
      material: if(leaf[:material], do: leaf.material.id),
      matrix: matrix(leaf.pose),
      color: color,
      display: Tuple.to_list(Keyword.fetch!(leaf.options, :display_offset)),
      exploded: Tuple.to_list(Keyword.fetch!(leaf.options, :exploded_offset))
    }
    |> regions(leaf.result)
  end

  # A member is moved, hidden and selected as one item, whatever it is made of.
  # Its mesh has the colors.
  defp regions(item, %Part.Result{} = part) do
    regions =
      for %{name: name, material: material} <- part.regions,
          do: %{name: name, material: material.id, color: Tuple.to_list(Material.rgb(material))}

    Map.put(item, :regions, regions)
  end

  defp regions(item, _), do: item

  def matrix(%{u: {a, b, c}, v: {d, e, f}, n: {g, h, i}, origin: {x, y, z}}),
    do: [a, b, c, 0, d, e, f, 0, g, h, i, 0, x, y, z, 1]

  defp meshes(leaves, opts) do
    leaves
    |> Enum.uniq_by(& &1.local.revision)
    |> Enum.reduce_while({:ok, %{}}, fn leaf, {:ok, acc} ->
      with {:ok, local} <- Geometry.result(leaf.local),
           {:ok, data} <- Smith.Kino.Data.build(local, opts) do
        mesh = Map.take(data, [:vertices, :triangles, :lines, :edge_lines, :triangle_colors])

        if mesh.triangles == [] and not Enum.any?(mesh.lines, &match?([_, _ | _], &1)),
          do: {:halt, {:error, :empty_shape}},
          else: {:cont, {:ok, Map.put(acc, local.revision, mesh)}}
      else
        error -> {:halt, error}
      end
    end)
  end
end
