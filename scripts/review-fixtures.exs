[dir] = System.argv()
File.mkdir_p!(dir)

{:ok, _} =
  Smith.Review.export(Smith.box(32, 16, 4) |> Smith.hole(on: :top, diameter: 6, through: :all),
    path: Path.join(dir, "Plate.html"),
    title: "Plate </script><script>window.injected = true</script> · Ω",
    views: [:isometric, :top, :right]
  )
