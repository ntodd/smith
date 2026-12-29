# Developing Smith

Smith is an independent repository at [ntodd/smith](https://github.com/ntodd/smith).
OCEx is a versioned Hex dependency. No parent repository or sibling checkout is required.

```sh
mix deps.get
sh deps/ocex/scripts/install-occt.sh
make check docs notebooks
make package package-smoke
```

The toolkit installer is needed once per supported OCCT installation. See
[OCEx installation](https://hexdocs.pm/ocex/installation.html) for prerequisites.

Before OCEx is published, or while developing both libraries, opt into a local checkout:

```sh
export OCEX_PATH=/absolute/path/to/ocex
mix deps.get
make check docs
make models
```

This variable is an explicit development option, not an automatic sibling lookup.
The standalone model scripts honor it too. Unset it before public dependency or
publication checks. Hosted CI runs the release checks with the locked public
Hex dependency. One Linux job also exercises the clearance geometry against
a pinned OCEx checkout in a separate build directory. Studio rendering is
required in the test suite and in the
isolated consumer. See [studio benchmarks](../benchmarks/STUDIO.md) for
the timing breakdown. For a release, run `make release-check` and follow the
[coordinated release checklist](releasing.md).

`make check` runs formatting, warnings-as-errors compilation, behavioral tests,
doctests, and public model acceptance tests. `make docs` executes README/guide code
and generates ExDoc with warnings treated as errors. `make notebooks` evaluates model cells using local dependencies;
notebook setup is exercised separately when checking installation.

Public clip and plant stand sources and frozen-reference tests live in [models](../models/README.md).
Run `make view` to export both and reload the shared CAD viewer. The viewer requires
Node 22+ and a service at `http://127.0.0.1:3939/viewer`; modeling and Livebook do not.

## Checking evaluation optimizations

`test/evaluation_property_test.exs` runs 24 cases per property by default.
It uses OTP 27+ trace sessions to count calls into OCEx. The tests run
synchronously because the counters and cache are shared across processes.
They compare batched and cached recipes with stepwise evaluation. Edits that
move a boss can leave the volume unchanged, so the tests check for material
differences in both directions. Invalid recipes must still identify the
first failing operation.

To repeat a larger run, use the seed printed by ExUnit and the same case
count, for example

```sh
SMITH_PROPERTY_RUNS=400 mix test test/evaluation_property_test.exs --seed 1408 --timeout 300000
```

## Reproducing generated geometry tests

The SVG suite runs four StreamData properties with 24 cases each. They check
circle strokes near the diameter, coincident paint boundaries, clipping
across a seam, and hidden recesses under inlays. The paint test counts
square millimeters independently of the CAD operations. It checks each
color volume and probes every cell center so a flipped design cannot pass
on area alone. StreamData is a test-only dependency.

For a larger sample, supply a positive case count per property and a seed.

```sh
SMITH_PROPERTY_RUNS=400 mix test test/svg_property_test.exs --seed 1408 --timeout 180000
```

Replay a failure with the same ExUnit seed, case count and dependency lock.
StreamData shrinks the generated inputs. Keep the smallest reproducer as a
regression test alongside the property when fixing a defect.

### 3MF readback

`test/three_mf_property_test.exs` exports 24 generated multi-material
parts by default. It reads the archive and checks where each region lands
and which material it uses. Cases include repeated materials and distinct
materials with the same display color.

### Extended runs

The **Extended geometry properties** workflow runs nightly on Linux, on
manual dispatch and when a PR changes the workflow itself. Each run uses
three new seeds and 400 cases per property across `test/*_property_test.exs`.
The log prints each replay command before the tests start. To reproduce
a failure, use the same commit, runtime and seed. For example, run

```sh
SMITH_PROPERTY_RUNS=400 mix test test/*_property_test.exs --seed 1408 --timeout 300000
```

## Test an unpublished OCEx dependency

Build OCEx's archive in its own repository, then pass the archive explicitly:

```sh
make package
OCEX_ARCHIVE=/absolute/path/to/ocex-0.5.0.tar make package-smoke
```

Without `OCEX_ARCHIVE`, the check fetches the OCEx version recorded in `mix.lock` from Hex. The consumer runs
outside the checkout with fresh caches and installs both packages from archives;
it does not use a path dependency. It checks native geometry, STEP exchange,
serialized STL topology, 3MF contents, and Kino's optional dependency behavior.

## Standalone reviews

Node 22+ runs the review pose properties in `mix test`. They compare the same
JavaScript shipped in the HTML file against fresh native assembly vertices.
The optional browser check uses Playwright outside the project dependency tree:

```sh
export REVIEW_DIR="$(mktemp -d)"
export NODE_PATH="$REVIEW_DIR/node_modules"
npm install --prefix "$REVIEW_DIR" playwright@1.66.1
"$NODE_PATH/.bin/playwright" install --only-shell chromium
mix run scripts/viewport-fixtures.exs "$REVIEW_DIR"
mix run scripts/review-fixtures.exs "$REVIEW_DIR"
node --test scripts/viewport.test.cjs scripts/review.test.cjs
```

The test opens real `file://` URLs with networking disabled. Screenshots and
HTML are in `REVIEW_DIR`. For a distributable example run `mix run examples/review.exs`.

## Interactive documentation previews

`mix docs` evaluates marked examples and writes browser snapshots to the ignored
`.doc-preview-assets/` directory. ExDoc includes those snapshots and the shared Kino
renderer in its output. Serve `doc/` over HTTP to try the previews locally; browser
module loading does not work from a `file://` URL.

To add a preview, place this after a guide code block that defines `part`:

```html
<div class="smith-doc-preview" data-preview="unique-name" data-model="part" data-label="Part">
<p>Interactive 3D preview available in HexDocs.</p>
</div>
```

Add a preview after each example that constructs, changes, inspects, or exports
geometry. When an example produces several variants, show each one. Setup code,
numeric coordinate queries, and deliberate error examples need no preview.

Names must be unique across the README, guides, and API docs. The model attribute
names a variable from the preceding code: a recipe, evaluated result, successful
result tuple, native shape, selection list, mesh, drawing, or SVG string.
The builder evaluates Elixir blocks in document order, skipping `Mix.install`
because Mix already supplies dependencies. In API docstrings, place the same marker
after the indented IEx example. Each docstring has its own evaluation scope;
ExUnit still checks its expected outputs as doctests.

Surfaces use the shared Kino mesh payload. Wire-only results use sampled curves.
Drawings show the SVG produced by `Smith.Drawing`, including hidden-line styling.
For print-placement examples, read the exported STL back and preview that mesh.
Temporary exports are removed after the build; removed examples lose their stale
assets. Failed examples and empty geometric previews stop documentation generation.

Preview frames load on demand. They use the same JavaScript as Livebook and
contain a geometry snapshot, so editing and reevaluating a design still requires
Elixir. The fallback text or image remains visible in Markdown and without JavaScript.
