defmodule Smith.ReviewFile do
  def read!(path) do
    [_, data] =
      Regex.run(
        ~r/<script id="payload" type="application\/octet-stream">([^<]+)<\/script>/,
        File.read!(path)
      )

    data |> Base.decode64!() |> :zlib.gunzip() |> JSON.decode!()
  end
end
