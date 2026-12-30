defmodule Smith.ProfileRulesTest do
  use ExUnit.Case, async: true
  alias Smith.{Inspection, PrintProfile}

  test "structural and decorative rules use different thresholds and retain excluded evidence" do
    base = Smith.box(16, 12, 1.0)
    letter = Smith.box(0.5, 8, 0.2, at: {4, 2, 1.0})
    {:ok, insert} = base |> Smith.fuse(letter) |> Smith.evaluate()
    profile = PrintProfile.new(:workbench, minimum_wall: 1.2, minimum_feature: 0.42)

    opts = [
      profile: profile,
      features: %{insert: %{lettering: {:added, base, insert.revision}}},
      checks: [
        {:wall_thickness, :insert, except: [:lettering]},
        {:feature_width, :insert, only: [:lettering], normal: {0, 0, 1}},
        {:feature_width, :insert, only: [:lettering], normal: {0, 0, 1}, minimum: 0.6}
      ]
    ]

    assert {:ok, report} = Inspection.run(%{insert: insert}, opts)
    assert [body, ink, strict] = report.checks
    assert body.status == :failed
    assert_in_delta body.measured, 1.0, 1.0e-6
    assert ink.status == :passed
    assert_in_delta ink.measured, 0.5, 1.0e-6
    assert strict.status == :failed
    assert {:ok, json} = Inspection.json(report)
    data = JSON.decode!(json)
    assert data["profile"]["revision"] == profile.revision
    assert hd(data["checks"])["scope"]["names"] == ["lettering"]
    assert Enum.at(data["checks"], 1)["expected"] == 0.42
    assert {:ok, stale} = Inspection.run(%{insert: base}, opts)
    assert stale.status == :error
  end

  test "invalid names and tampered profile data never disable checks" do
    model = Smith.box(1, 1, 1)
    p = PrintProfile.preset(:pla)

    assert {:error, :revision_mismatch} =
             Inspection.run(%{m: model}, profile: %{p | minimum_wall: 0.02})

    assert {:error, :unknown_model} =
             Inspection.run(%{m: model},
               profile: p,
               features: %{wrong: %{accent: {:solid, model}}}
             )

    assert {:ok, %{status: :error}} =
             Inspection.run(%{m: model},
               profile: p,
               checks: [{:wall_thickness, :m, except: [:lost]}]
             )

    assert {:ok, %{status: :error}} =
             Inspection.run(%{m: model},
               profile: p,
               checks: [{:wall_thickness, :m, minimum: 1, minimum: 0.1}]
             )
  end
end
