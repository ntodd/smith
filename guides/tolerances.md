# Tolerances and print variation

A fit that works at its drawn size can still jam. Every part comes out slightly
different, and the worst parts meet sooner or later. `Smith.Tolerance` evaluates a
design at the limits of its dimensions and tells you the worst result, which parts
produce it, and which dimension matters most.

## Check a fit at its limits

A 12 mm rail runs in a 12.6 mm slot. The rail can be off by 0.1 mm and the slot by
0.15 mm. Does every pair keep at least 0.15 mm on each side?

```elixir
alias Smith.{Calibration, Inspection, PrintProfile, Tolerance}

fit = fn d -> %{gap: (d.slot - d.rail) / 2} end

{:ok, report} =
  Tolerance.analyze([rail: {12, 0.1}, slot: {12.6, 0.15}], fit,
    assume: :worst_at_limits,
    requirements: [gap: [minimum: 0.15]]
  )

:passed = report.status
[gap] = report.responses
%{rail: 12.1, slot: 12.45} = gap.worst.inputs
```

| Field | Value | Meaning |
| --- | --- | --- |
| `gap.nominal` | 0.3 mm | The drawn design |
| `gap.low.value` | 0.175 mm | Largest rail in the smallest slot |
| `gap.high.value` | 0.425 mm | Smallest rail in the largest slot |
| `gap.margin` | 0.025 mm | Worst gap minus the 0.15 mm requirement |

Each input is `{nominal, tolerance}`. Write `{8, {0.02, 0}}` for a dimension that can
only be up to 0.02 mm smaller, and `{8, 0}` for an exact one.

`assume: :worst_at_limits` is your statement that the extremes occur with every
dimension at a limit. That is true of sums and differences like this one, and it is
what makes a finite check a worst case. [Choose the assumption](#choose-the-assumption)
covers the rest.

## Find what to change

Ask for 0.25 mm and the same fit fails. `sensitivities` ranks the inputs by how far
each one moves the result.

```elixir
{:ok, failed} =
  Tolerance.analyze([rail: {12, 0.1}, slot: {12.6, 0.15}], fit,
    assume: :worst_at_limits,
    requirements: [gap: [minimum: 0.25]]
  )

:failed = failed.status
[%{sensitivities: [slot, rail]}] = failed.responses
{:slot, 0.15, 0.15} = {slot.input, Float.round(slot.effect, 3), Float.round(slot.estimated_shift, 3)}
{:rail, 0.1, -0.15} = {rail.input, Float.round(rail.effect, 3), Float.round(rail.estimated_shift, 3)}
```

`effect` compares the smallest slot with the largest one, so it covers the input's whole
band. Making the slot exact would recover half of its 0.15 mm, and making the rail exact
half of its 0.1 mm. Neither reaches 0.25 mm alone. `estimated_shift` is the change to one
nominal that would: draw the slot 0.15 mm wider, or the rail 0.15 mm narrower. It
extrapolates in a straight line, so apply the change and analyze again.

If you require both a `minimum:` and a `maximum:`, and the results spread wider than the
range between them, no shift can help. `estimated_shift` is then `nil`, and the fix is a
smaller tolerance.

## Measure your printer

A tolerance has to come from somewhere. For printed parts, print the same feature
several times, measure each copy, and let `Smith.Calibration.spread/2` do the
statistics. These are readings of five 6 mm bores and five 6 mm pins:

```elixir
{:ok, bores} = Calibration.spread([5.86, 5.9, 5.88, 5.84, 5.92], modeled: 6)
{:ok, pins} = Calibration.spread([6.07, 6.05, 6.09, 6.06, 6.08], modeled: 6)

profile =
  PrintProfile.preset(:pla)
  |> PrintProfile.override(
    hole_compensation: bores.compensation,
    hole_variation: bores.variation,
    shaft_compensation: pins.compensation,
    shaft_variation: pins.variation
  )

{0.06, 0.08} = {Float.round(profile.hole_compensation, 3), Float.round(profile.hole_variation, 3)}
{-0.035, 0.04} = {Float.round(profile.shaft_compensation, 3), Float.round(profile.shaft_variation, 3)}
```

These bores print 0.12 mm small on average, so the drawn radius needs +0.06 mm. After
that correction, one bore can still be 0.08 mm off per side. Compensation fixes the
average. Variation is what remains, and only clearance can absorb it.

- Measure the feature your design depends on, along the same axis. A bore says nothing
  about how high a printed step comes out, and a 6 mm bore little about a 40 mm slot.
- Measure separately printed copies. Five readings of one part test your calipers. Five
  bores on one plate show how a plate varies, not how prints differ from day to day.
- Print more than three. The band uses a tolerance factor that covers 95% of parts
  with 95% confidence: 9.8 standard deviations from three samples, 3.4 from ten.
- `:modeled` is the diameter you drew, including any compensation already applied.
- Both results are **per side**. A full width or height varies by twice `variation`.

Presets leave the variations `nil`, and `Smith.Tolerance` refuses `nil` with
`:unmeasured_variation`. Changing the material, nozzle, line width or layer height of a
profile resets them, because they described the old process.

## Check the geometry across that variation

The function you analyze can build the parts and measure them. This pivot has a 6 mm pin
like the ones measured, in a bore close to that size. Each input is an error per side.

```elixir
pivot = fn error ->
  %{
    pin: Smith.cylinder(3 + error.shaft, 14, at: {0, 0, -2}),
    socket:
      Smith.box(16, 16, 10, at: {-8, -8, 0})
      |> Smith.cut(Smith.cylinder(3.25 + error.hole, 12, at: {0, 0, -1}))
  }
end

variation = [hole: {0, profile.hole_variation}, shaft: {0, profile.shaft_variation}]

{:ok, printed} =
  Tolerance.analyze(
    variation,
    fn error ->
      parts = pivot.(error)
      %{gap: Inspection.clearance(parts.pin, against: parts.socket)}
    end,
    assume: :worst_at_limits,
    requirements: [gap: [minimum: 0.1]]
  )

:passed = printed.status
[%{worst: worst}] = printed.responses
0.13 = Float.round(worst.value, 2)
tightest = worst.inputs |> pivot.() |> Map.values() |> Enum.map(&Smith.Case.evaluate!/1)
```

<div class="smith-doc-preview" data-preview="tolerance-tightest-pivot" data-model="tightest" data-label="Tightest pin and socket within the measured variation">
<p>Interactive preview available in HexDocs.</p>
</div>

The errors are centered on zero, so this analysis assumes that you apply the compensation
to the pin and bore you print. To check parts as they come out today, use what you
measured as the nominal instead: `{spread.mean, 2 * spread.variation}` for a diameter,
width or height. [`examples/tolerances.exs`](https://github.com/ntodd/smith/blob/main/examples/tolerances.exs)
does this for five sizes of the sliding box.

Overlapping parts have no gap to measure. If a combination overlaps, the response fails
with `limit: :overlap` and reports the volume in `worst.interference_mm3`. This applies to
every requirement on a clearance, even one with only a `maximum:`.

## Name the cause, not each dimension

Inputs vary independently of each other. If one cause moves several dimensions, make the
cause the input. A shelf sits on two 40 mm posts and may be at most 0.1 mm out of level:

```elixir
step = fn d -> %{step: (40 + d.left) - (40 + d.right)} end
opts = [assume: :worst_at_limits, requirements: [step: [minimum: -0.1, maximum: 0.1]]]

# Posts from two separate prints can be off in opposite directions.
{:ok, %{status: :failed}} = Tolerance.analyze([left: {0, 0.08}, right: {0, 0.08}], step, opts)

# If a print makes both of its posts equally tall or short, the error cancels.
{:ok, %{status: :passed}} =
  Tolerance.analyze([print: {0, 0.08}], &step.(%{left: &1.print, right: &1.print}), opts)
```

Not every shared error cancels. A printer that makes all outlines 0.05 mm fat narrows a
slot from both sides, so a 20 mm slot becomes 19.9 mm. Write the function to match:
`20 - 2 * d.growth`.

Getting this wrong costs you in both directions. Treating a shared error as independent
demands clearance you do not need. Treating independent errors as shared hides a fit that
can jam.

## Choose the assumption

| Response | Use | Coverage |
| --- | --- | --- |
| Sums and differences of dimensions | `assume: :worst_at_limits` | `:worst_case` |
| Rises or falls steadily with each input, such as a gap between parts that only grow or shrink | `assume: :worst_at_limits` | `:worst_case` |
| Can turn around inside the band, such as an angle passing vertical or a cam at its peak | `assume: :nothing, levels: 9` | `:sampled` |
| You are not sure | `assume: :nothing, levels: 9` | `:sampled` |

With `:worst_at_limits` Smith also evaluates the nominal and each input on its own. If
one of those is worse than every combination of limits, the assumption is wrong. The
report then has status `:error` and reason `:assumption_contradicted`, even if a response
is already known to have `:failed`. This catches a mistake when it shows up at those
points. It does not prove the assumption.

```elixir
# A crank is highest at 90 degrees, in the middle of this band.
crank = fn d -> %{height: 10 * :math.sin(d.angle * :math.pi() / 180)} end
limit = [requirements: [height: [maximum: 10]]]

{:ok, wrong} = Tolerance.analyze([angle: {90, 5}], crank, [assume: :worst_at_limits] ++ limit)
{:error, :assumption_contradicted} = {wrong.status, wrong.reason}

{:ok, sampled} = Tolerance.analyze([angle: {90, 5}], crank, [assume: :nothing, levels: 9] ++ limit)
{:passed, :sampled} = {sampled.status, sampled.coverage}
```

Combinations double with each input. Nine inputs need 531 evaluations, which is instant
for arithmetic and slow for a detailed model. Combine dimensions that share a cause and
set exact ones to 0. `:max_evaluations` refuses an oversized analysis before it starts.

## Keep it as a test

`Smith.Case.assert_tolerance/3` takes the same arguments. With `model:` a failure also
writes a review that shows the nominal design beside the worst one.

```elixir
import Smith.Case

assert_tolerance variation,
  fn error ->
    parts = pivot.(error)
    %{gap: Inspection.clearance(parts.pin, against: parts.socket)}
  end,
  assume: :worst_at_limits,
  requirements: [gap: [minimum: 0.1]],
  model: pivot
```

Requiring 0.2 mm instead would fail like this:

```text
Requirement failed: gap across tolerances

  worst      0.129588 mm at hole -0.080274, shaft 0.040137
  required   at least 0.2 mm
  short by   0.070412 mm
  nominal    0.25 mm
  hole       moves it 0.160549 mm; about +0.070412 on its nominal would fix it (estimate)
  shaft      moves it 0.080274 mm; about -0.070412 on its nominal would fix it (estimate)
  coverage   all combinations of limits, 9 designs
```

The sliding box in [executable requirements](requirements.md#a-complete-example) has a test
like this. It varies five sizes and checks both the lid gap and how far the catch stands in
front of the lid.

## What the answer covers

The result is a worst case over the variation you supplied. It does not assume parts
average out, so it can be stricter than a statistical stack-up of many dimensions. Smith
does not estimate a failure rate: that needs the distribution of every dimension, which a
handful of coupons cannot give you.

It covers size. Warping, a bent part, surface roughness, wear and a slicer that rounds a
small feature away are outside it. To feel how the worst fit moves, print a pair at the
dimensions in `worst.inputs`. The printer adds its own error to that pair too, so measure it
before you draw a conclusion.

## Work with a coding agent

1. Look for measured variations in the project's profile. If they are `nil`, ask for
   measurements. Do not fill in a typical value, and do not reuse a measurement for a
   different kind of feature or axis.
2. Prefer arithmetic for a stack of dimensions, and geometry when shape matters.
3. Give one input to each independent cause.
4. State `:worst_at_limits` only if you can say why each input pushes the result one way.
   Otherwise sample, and say that the result is sampled.
5. Read `status`, then `errors`, then `worst`. Change a nominal by its `estimated_shift`,
   and analyze again before you report a fix. If the shift is `nil` on a failure, the spread
   is too wide or the parts overlap.
6. Do not raise a tolerance or relax a requirement to get a pass.
