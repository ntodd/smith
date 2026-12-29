defmodule Smith.TravelReportTest do
  use ExUnit.Case, async: true
  alias Smith.{Assembly, Inspection, Plane}
  @moduletag :tmp_dir

  @motion [direction: {1, 0, 0}, distance: 8, resolution: 0.05]
  defp fixture do
    %{
      slide: Smith.box(1, 1, 1),
      stop: Smith.box(1, 1, 1, at: {6, 0, 0}),
      rail: Smith.box(5, 1, 1, at: {0, 1.1, 0})
    }
  end

  test "a stop must engage inside its window, even when the requested path passes through it", %{
    tmp_dir: dir
  } do
    slide = @motion ++ [minimum: 0.25, tolerance: 1.0e-6]
    contact = @motion ++ [expected: 5, tolerance: 0.1]

    assert {:ok, report} =
             Inspection.run(fixture(),
               checks: [
                 {:travel, :slide, [:rail, :stop], slide},
                 {:first_contact, :slide, :stop, contact},
                 {:first_contact, :slide, :rail, contact},
                 {:first_contact, :slide, :stop, Keyword.put(contact, :expected, 6)}
               ]
             )

    assert report.status == :failed
    assert [path, stop, absent, early] = report.checks
    assert path.status == :failed
    assert path.first_violation.against == "rail"
    assert path.first_interference.against == "stop"
    assert path.expected == 0.25
    assert path.measured == 0.0
    assert stop.status == :passed
    assert stop.unit == :mm
    assert_in_delta stop.measured, 5, 0.05
    assert absent.status == :failed
    assert absent.measured == nil
    assert early.status == :failed
    assert {:ok, bundle} = Inspection.write(report, dir, views: [])
    decoded = File.read!(bundle.report) |> JSON.decode!()
    assert get_in(hd(decoded["checks"]), ["first_interference", "bounds"]) != nil
    assert Enum.any?(bundle.artifacts, &(&1.kind == :diagnostic and &1.model == "check-1"))
    assert File.exists?(Path.join(bundle.directory, hd(bundle.artifacts).path))
  end

  test "an unobserved early rib precludes a passing stop and a definite absence" do
    slide = Smith.box(0.04, 1, 1)
    rib = Smith.box(0.02, 1, 1, at: {3.14, 0, 0})
    sources = %{slide: slide, rib: rib, both: Smith.compound([rib, fixture().stop])}
    motion = [direction: {1, 0, 0}, distance: 8, resolution: 1, expected: 6, tolerance: 1]
    checks = for target <- [:both, :rib], do: {:first_contact, :slide, target, motion}
    assert {:ok, report} = Inspection.run(sources, checks: checks)
    assert [later, missing] = report.checks
    assert later.first_contact.at == 6
    assert later.analysis.possible_contact_from < 5
    assert missing.first_contact == nil

    for check <- report.checks do
      assert check.status == :error
      assert check.reason == :inconclusive_contact
    end
  end

  test "overflow in a stop window does not abort subsequent requirements" do
    checks = [
      {:first_contact, :slide, :stop, @motion ++ [expected: 1.0e308, tolerance: 1.0e308]},
      {:first_contact, :slide, :stop, @motion ++ [expected: 5, tolerance: Integer.pow(10, 350)]},
      {:first_contact, :slide, :stop,
       [direction: {1, 0, 0}, distance: 8, expected: 5, tolerance: 0.1]}
    ]

    assert {:ok, report} = Inspection.run(fixture(), checks: checks)
    assert [a, b, stop] = report.checks
    assert a.status == :error and b.status == :error
    assert stop.status == :passed
  end

  test "starting inside material is not meeting a stop at zero" do
    check = {:first_contact, :slide, :stop, @motion ++ [expected: 0, tolerance: 0.1]}
    assert {:ok, report} = Inspection.run(%{fixture() | stop: fixture().slide}, checks: [check])
    assert report.status == :failed
  end

  test "missing names and bad check specifications retain check errors" do
    opts = @motion ++ [minimum: 0, tolerance: 1.0e-6]

    assert {:ok, report} =
             Inspection.run(fixture(),
               checks: [
                 {:travel, :slide, [:missing], opts},
                 {:travel, :slide, [:rail, "rail"], opts},
                 {:travel, :slide, [], opts},
                 {:travel, :slide, [:rail], [against: []] ++ opts},
                 {:first_contact, :slide, :stop, @motion ++ [expected: -2, tolerance: 0.1]},
                 {:travel, :slide, [:stop], Keyword.put(opts, :max_evaluations, 2)}
               ]
             )

    assert report.status == :error
    assert Enum.all?(report.checks, &(&1.status == :error))
    assert hd(report.checks).reason == :unknown_model
    assert List.last(report.checks).reason == :evaluation_limit
  end

  test "reports retain reference revisions without serializing the assembly tree", %{tmp_dir: dir} do
    model =
      Assembly.new(:fixture)
      |> Assembly.part(:base, Smith.box(1, 1, 1, at: {-2, 0, 0}))
      |> Assembly.part(:slider, Smith.box(1, 1, 1))
      |> Assembly.reference(:stop, fixture().stop)
      |> Assembly.joint(:track, on: :base, at: Plane.yz())
      |> Assembly.joint(:slide, on: :slider, at: Plane.yz())
      |> Assembly.connect(:slide, to: :track, kind: :linear, offset: 2)

    assert {:ok, assembled} = Smith.evaluate(model)
    assert {:ok, ref} = Assembly.fetch(assembled, :stop)
    opts = [joint: :slide, offset: {0, 8}, tolerance: 0.1, resolution: 0.05]

    for source <- [model, assembled, {:ok, assembled}] do
      assert {:ok, report} =
               Inspection.run(%{fixture: source},
                 checks: [
                   {:first_contact, :fixture, :stop, opts ++ [expected: 5]},
                   {:travel, :fixture, [:stop], opts ++ [minimum: 0]}
                 ]
               )

      assert [stop, path] = report.checks
      assert stop.status == :passed
      assert path.status == :failed
      assert path.joint.obstacles["stop"] == ref.revision
      assert path.models == ["fixture"]
      assert path.source_revision == assembled.revision
      assert {:ok, data} = Inspection.json(report)
      refute data =~ "#Reference"
      assert get_in(JSON.decode!(data), ["models", "fixture", "revision"]) == assembled.revision
      assert {:ok, _} = Inspection.write(report, dir, views: [], sections: [Plane.xy(z: 0.5)])
    end
  end
end
