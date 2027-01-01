defmodule Smith.Geometry do
  @moduledoc false
  alias Smith.{Result, Assembly}

  def result(%Result{} = result) do
    with {:ok, brep} <- OCEx.to_brep(result.shape),
         true <- hash(brep) == result.revision do
      {:ok, result}
    else
      false -> {:error, :revision_mismatch}
      error -> error
    end
  end

  def result(%Smith.Part.Result{} = result) do
    with {:ok, brep} <- OCEx.to_brep(result.shape),
         :ok <- Smith.Part.validate(result, brep),
         do: {:ok, result}
  end

  def result(%Assembly.Result{} = result) do
    with :ok <- Assembly.validate_result(result), do: snapshot(result.shape)
  end

  def result(%OCEx.Shape{} = shape), do: snapshot(shape)
  def result({:ok, result}), do: result(result)
  def result({:error, _} = error), do: error
  def result(source), do: Smith.evaluate(source)

  def snapshot(shape) do
    with {:ok, true} <- OCEx.valid?(shape), {:ok, brep} <- OCEx.to_brep(shape) do
      {:ok, %Result{shape: shape, revision: hash(brep)}}
    else
      {:ok, false} -> {:error, :invalid_shape}
      error -> error
    end
  end

  # Moves a placed result without evaluating it again. `fun` maps one shape, and has to
  # be the same rigid transform for every shape of a material part.
  def transform(%Smith.Part.Result{} = part, fun), do: Smith.Part.transform(part, fun)

  def transform(result, fun) do
    with {:ok, shape} <- fun.(result.shape),
         {:ok, brep} <- OCEx.to_brep(shape),
         do: {:ok, %Result{shape: shape, revision: hash(brep)}}
  end

  def hash(binary), do: Base.encode16(:crypto.hash(:sha256, binary), case: :lower)

  def vector(a, b),
    do: Enum.zip_with(Tuple.to_list(a), Tuple.to_list(b), &(&1 - &2)) |> List.to_tuple()

  def add(a, b),
    do: Enum.zip_with(Tuple.to_list(a), Tuple.to_list(b), &(&1 + &2)) |> List.to_tuple()

  def scale(a, n), do: a |> Tuple.to_list() |> Enum.map(&(&1 * n)) |> List.to_tuple()
  def dot(a, b), do: Enum.zip_with(Tuple.to_list(a), Tuple.to_list(b), &(&1 * &2)) |> Enum.sum()
  def norm(a), do: :math.sqrt(dot(a, a))
  def point?(point), do: Smith.Options.point?(point)

  def unit({x, y, z}) when is_number(x) and is_number(y) and is_number(z) do
    size = max(abs(x), max(abs(y), abs(z)))

    if size > 0 do
      # Scale before squaring so the norm cannot overflow or underflow.
      vector = {x / size, y / size, z / size}
      {:ok, Smith.Plane.scale(vector, 1 / norm(vector))}
    else
      {:error, :invalid_options}
    end
  rescue
    ArithmeticError -> {:error, :invalid_options}
  end

  def unit(_), do: {:error, :invalid_options}

  # Rotate the shape, not its world bounding box: the latter overestimates
  # the support plane of inclined stock and moves a draft's neutral section.
  def span(shape, {x, y, z}) when abs(x) < 1.0e-150 and abs(y) < 1.0e-150 do
    with {:ok, {{_, _, lo}, {_, _, hi}}} <- OCEx.bounds(shape) do
      if z > 0, do: {:ok, {lo, hi}}, else: {:ok, {-hi, -lo}}
    end
  end

  def span(shape, {x, y, z}) do
    r = :math.sqrt(x * x + y * y)
    angle = :math.atan2(r, z) * 180 / :math.pi()

    with {:ok, aligned} <- OCEx.rotate(shape, {0, 0, 0}, {y / r, -x / r, 0}, angle),
         do: span(aligned, {0, 0, 1})
  end

  # Inspection needs the connection tree, not just the installed compound.
  def inspection_result({:ok, source}), do: inspection_result(source)

  def inspection_result(%Assembly.Result{} = assembly) do
    with :ok <- Assembly.validate_result(assembly), do: {:ok, assembly}
  end

  def inspection_result(source), do: result(source)

  def fetch(sources, name) when (is_atom(name) and not is_nil(name)) or is_binary(name) do
    case Map.fetch(sources, to_string(name)) do
      {:ok, r} -> {:ok, r}
      :error -> {:error, :unknown_model}
    end
  end

  def fetch(_, _), do: {:error, :invalid_name}

  def names(sources) do
    if Enum.all?(Map.keys(sources), &(is_atom(&1) or is_binary(&1))) do
      pairs =
        sources
        |> Enum.map(fn {name, value} -> {to_string(name), value} end)
        |> Enum.sort_by(&elem(&1, 0))

      if length(pairs) == length(Enum.uniq_by(pairs, &elem(&1, 0))),
        do: {:ok, pairs},
        else: {:error, :duplicate_name}
    else
      {:error, :invalid_name}
    end
  end

  def options(opts, allowed),
    do:
      is_list(opts) and Keyword.keyword?(opts) and
        length(opts) == length(Enum.uniq_by(opts, &elem(&1, 0))) and
        Enum.all?(Keyword.keys(opts), &(&1 in allowed))

  # A box around the shape that is quick to measure and may be a little large. Older
  # OCEx releases only have the precise bounds.
  def envelope(shape) do
    if Code.ensure_loaded?(OCEx.Internal) and function_exported?(OCEx.Internal, :envelope, 1),
      do: apply(OCEx.Internal, :envelope, [shape]),
      else: OCEx.bounds(shape)
  end

  def collect(values, fun) do
    Enum.reduce_while(values, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  def json(value) when is_tuple(value), do: value |> Tuple.to_list() |> json()
  def json(value) when is_list(value), do: Enum.map(value, &json/1)
  def json(%_{} = value), do: value |> Map.from_struct() |> json()
  def json(value) when is_map(value), do: Map.new(value, fn {k, v} -> {to_string(k), json(v)} end)
  def json(value), do: value
end
