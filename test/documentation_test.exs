defmodule Smith.DocumentationTest do
  use ExUnit.Case, async: true

  doctest Smith
  doctest Smith.Error
  doctest Smith.Path
  doctest Smith.Selector
  doctest Smith.Plane
  doctest Smith.Sketch
  doctest Smith.Assembly
  doctest Smith.Export
  doctest Smith.Drawing
  doctest Smith.Mesh
  doctest Smith.Kino
  doctest Smith.Inspection
  doctest Smith.Tolerance
  doctest Smith.Calibration
end
