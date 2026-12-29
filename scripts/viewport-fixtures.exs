alias Smith.{Assembly, Kino}
[dir] = System.argv()
File.mkdir_p!(dir)

{:ok, fixture} =
  Assembly.new(:fixture)
  |> Assembly.part(:first, Smith.box(8, 14, 3))
  |> Assembly.part(:second, Smith.box(8, 14, 3), position: {14, 0, 0})
  |> Smith.evaluate()

{:ok, components} = Kino.Data.preview(fixture, label: "Two instances", view: :top)
{:ok, simple} = Kino.Data.build(fixture, label: "Documentation preview")
{:ok, path} = Smith.evaluate(Smith.Path.new([Smith.line({0, 0, 0}, {10, 0, 0})]))
{:ok, curve} = Kino.Data.build(path, label: "Curve")

{:ok, painted} =
  Kino.Data.build_layers(
    [{Smith.box(5, 8, 3), {220, 80, 60}}, {Smith.box(5, 8, 3, at: {7, 0, 0}), {40, 120, 210}}],
    view: :top
  )

for {name, data} <- [components: components, simple: simple, curve: curve, painted: painted],
    do: File.write!(Path.join(dir, "#{name}.json"), JSON.encode!(data))
