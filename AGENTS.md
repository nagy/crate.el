# AGENTS.md — crate.el

## Purpose

Emacs Lisp package that browses Rust crates from a local crates.io SQLite
database. It renders a detail buffer through the `list-mode` detail layer,
a `list-mode` browse table, and an item table of a crate from rustdoc
JSON. The rustdoc builds run through Nix, or through `cargo doc` for a
local crate. Requires Emacs 31.1. License: AGPL3+. `README.org` holds the
user-facing behaviour and every key binding.

## Layout

- `crate.el`: database access, crate records, detail map and buffer, collection declaration, browse table, typed values, Embark targets.
- `crate-tree.el`: rustdoc JSON parser, item table on `list-mode`, local and database builds.
- `ol-crate.el`: the `crate:` Org link type, loaded on demand.
- `evil-crate.el`: optional Evil key layer.
- `crate-buffer-url.el`: optional `buffer-url` provider for crate detail buffers.
- `flake.nix`: the house Emacs flake part (`pkgs.emacsPackages.melpaBuild`) plus this repository's own pieces: the fixture database, the three rustdoc builds, the screenshot, the two rustdoc checks and the `github:nagy/emacs-list-mode` input.
- `nix/`: fixture database (`test-crates-db.nix`), the three rustdoc builds (`crate-doc.nix`, `harness-doc.nix`, `tree-doc.nix`), screenshot.
- `test/`: one suite per source unit, plus `crate-test-helper.el` for shared fixtures.
- `test/fixtures/harness/`: dependency-free crate for the parser and the `cargo-modules` parity test.
- `docs/adr/`: accepted decisions on the rustdoc pipeline, list-mode details and local crates.
- `CONTEXT.md`: domain glossary.

## Build and test

- `nix flake check`: the gate: package and ERT suite, lint, the two rustdoc checks and treefmt. Run before done.
- `emacs --batch -L . -L test -l test/crate-tree-test.el -f ert-run-tests-batch-and-exit`: one suite in the dev shell. A test that needs a Nix fixture skips.
- `nix build .#screenshot`: regenerate the README screenshot and its branch.
- `nix fmt`: nixfmt over the Nix files. No Elisp formatter.

## Architecture

Data flow: one SQLite row or one `cargo metadata` package builds one
`crate-record` struct through `crate-record-from-row` or
`crate-record-from-cargo`, a `crate-detail-row` answers its detail map
through `list-row-details`, and `list-detail-render` prints the map as a
`magit-section` tree. The tree parser turns the same rustdoc document
into one `crate-tree-item` struct per item, and a `crate-tree-row` wraps
each item for the item table.

### Data model

`crate-record` is the crate metadata object in `crate-data`; its slots
hold the crates-table columns, the local `path`, and the local
`dependencies`.  `crate-dependency` is one dependency row, with `source`
holding the `(KIND . TARGET)` spec of a local path or git dependency.
Caches hold these objects; detail, browse, annotation, copy and tree code
read their slots.  Keep `crate-detail-fields` customizable through
`crate-record-field` instead of hard-coding only the default fields.

### Data sources

`crate--crate` reads one row through the `name` primary key and memoizes
it. `crate--list` reads every row, so only a view over every crate calls
it. `crate--canonical-name` gives the one lookup form: downcase, then
hyphens to underscores.

`crate-record-from-cargo` maps a `cargo metadata` package onto a
`crate-record`, so the detail map serves a local crate and a database
crate alike.  A non-nil `path` slot tells the two apart; the buffer
local `crate-local-path` mirrors it for the commands and bookmarks.

### Rustdoc JSON pipeline

Two producers fill two caches. For a database crate, `crate-doc--start-build`
runs `nix-build` on `nix/crate-doc.nix` and stores the document in
`crate-doc--cache`. For a local crate, `crate-tree--start-local-build`
runs `cargo doc` with JSON output and stores the document under the
manifest. A local build resists the network and the crate tree:
`crate-tree--doc-arguments` passes `--frozen` when a `Cargo.lock`
exists, `--offline` otherwise, and `CARGO_TARGET_DIR` points at
`crate-tree-target-directory`, which by default names a cache
directory keyed by the manifest, the lockfile and the rustc version.
A build thus writes no `target` directory into the crate and no
lockfile change, and a second Emacs session reuses its output.

A local crate builds in the Nix sandbox first. `crate-tree--start-nix-build`
runs `nix-build nix/tree-doc.nix --argstr crateDir WORKSPACE_ROOT
--argstr manifestPath REL --argstr libName NAME -o G croot`.
`tree-doc.nix` copies the workspace root through `builtins.path`, so a
member resolves its path dependencies, and `cargoDeps` comes from
`importCargoLock`, so a lockfile needs no vendor hash and the build
touches no network. A crate without a lockfile builds through plain
`stdenv` with `--offline`, which serves a dependency-free crate and
fails for every other one. `crate-tree--build-key` keys the cache
directory, so a changed source, lockfile or rustc selects a fresh
build, and a failed sandbox build keeps its log in
`*crate-tree-nix-build*` and retries through `cargo doc`, so a private
registry or a system library still documents. Both
`crate-doc--status` and `crate-tree--reason` hold
`running` or the reason that a crate has no document, and every entry
point shows that reason in place of the rows.

One build serves every waiting buffer. `crate-doc--waiters` and
`crate-doc--render-function` let a detail buffer and a tree of the same
crate share one Nix run. A generation counter drops the result of a
build that a cache refresh made stale.

### Rendering

`crate-mode` derives from `list-detail-mode`. A `crate-detail-row`
includes `list-row`, holds one `crate-record`, and its `list-row-details`
method returns the ordered detail map. The top-level
fields come from `crate-detail-fields`; Dependencies, Dependents, Modules
and Structure are fixed container sections, and every module-tree entry
is a nested map entry. `crate--render` installs the row and calls
`list-detail-render`, which owns point keeping and folds. Detail values
use the typed values: `url` for URL fields, `list-path` for paths,
`list-link` for the Structure link, `crate-link` for crate names,
`list-time` for timestamps, and `list-cell` for face runs. `crate-browse-mode` derives from `list-mode`;
a `crate-browse-row` includes `list-row` and answers `list-row-cells`,
`list-row-visit`, `list-row-help-echo` and `list-row-mouse-face`. The
base owns the walk, the sort, the column fit, the refresh and the point
keeping. `crate-tree-mode` derives from `list-mode`, one buffer for one
table. A `crate-tree-row` includes `list-row` and answers
`list-row-cells`, `list-row-children` and `list-row-cell-faces`; the
base owns the walk, the sibling sort, the column fit and the expansion
memory. An item keeps a display path and a unique row key built from
its path, kind and trait impl owner, so duplicate impl member names
stay unique and a fold and point survive a reprint. A name cell
builds its fold marker and child count with `list-cell`, so a run
keeps its face while the column or row face paints
the name alone. `crate-tree--folded` stays the one view state that the
mode owns, and every fold command writes it before it calls
`list-mode-collapse-row` or `list-mode-expand-row`, so a rebuild reopens
exactly the rows that the set leaves open. `crate-tree--source-root` names the directory that
the rustdoc spans are relative to: the workspace root of a local crate
or the vendored crate root in the Nix store. `crate-tree--set-source-root`
sets it from the root item's span and points `default-directory` there,
so ffap and `find-file-at-point` resolve the printed cell; Embark reads
the `crate-file` property. A database root is read-only, so a spawned
tool must write no GC root there.

### Collections

`crate--collection` returns the `list-collection` from
`list-mode-collection` that `find-crate` and `crate-browse-crates` share.
Its `search` function queries `crate--match-names` for the current input,
so completion still uses SQLite and honors `crate-completion-limit`; it
does not enumerate the full database.  The collection resolves a typed
name or URL to itself, annotates through `crate--annotate`, visits
through `crate--display-named`, and opens the table through
`crate-browse--open-list` with `name-list` and `name-prefix` context.
The CAPF returns `list-collection-completion-table` over the same
collection, and `crate-tree` reads its prompt through
`list-collection-read-row`.

### Optional layers

`crate.el` never requires `ol-crate.el`, `evil-crate.el`,
`crate-buffer-url.el` or any other optional package. Each integration
starts from a `with-eval-after-load` block, and each such file guards
the names that it borrows. `crate-buffer-url.el` installs its provider
in the buffer-local `buffer-url-provider-functions` of a `crate-mode`
buffer, alone, so a local crate answers nil instead of the git remote.

## Rules

- Never silence a byte-compile warning. Fix the warning.
- Run `nix flake check` before you report work as done.
- `evil-crate.el` must not require `crate.el`. When Evil loads first, that require signals "Recursive `require'".
- Detail sections follow the map shape: a container map is a section, a sequence joins, and a scalar is a field. Do not add a section hook or a second renderer.
- Let `list-mode` own both tables. A second walk, `tabulated-list-format` or a width computation in `crate.el` or `crate-tree.el` duplicates the base and drifts from it.
- The crate prompt, CAPF and browse table share one `list-collection` from
  `list-mode-collection`; it owns the SQL search rows, labels, annotations,
  raw input resolution, display visit and table opener.  Do not hand-write
  a completion table or table opener beside it.
- Use the `list-mode` typed values in detail maps and rows: `url`, `list-path`, `list-link`, `crate-link`, `list-time` and `list-cell`. Do not bring back `crate-url`, `crate-path` or custom point records.
- A fold writes `crate-tree--folded` and then calls `list-mode-collapse-row` or `list-mode-expand-row`. The base keeps its own expansion memory, so a bare `puthash` leaves it ahead and the next rebuild reopens the row.
- Keep `magit-section-inhibit-markers` at t. A marker per section end makes a render quadratic in the module tree.
- Call `crate--crate` unless the view spans every crate. One row costs one `crate-record`, and the full dump holds 358 423 records in a hash table.
- Keep `crate--canonical-name` as the single lookup form, and ask for both spellings when a name mixes separators.
- Cache a nil outcome with a `:failed` sentinel. `with-memoization` evaluates its place with `or`, so a nil body recomputes.
- A failed start or build stores its reason. Never answer a bare nil where the reader needs the fix.
- Do not hand-edit the `;; Version:` header, the `@testCratesDb@` and `@testHarnessJson@` placeholders, or the `cargo`/`rustc` defaults. The version comes from the header plus the part's commit-date suffix, the placeholders are substituted in a patched copy of `test/` that only the ERT phase reads, and the two programs arrive through `;; NIX-EMACS-PROGRAM:` annotations.
- Keep `Package-Requires` in the `crate.el` header alone. `crate-tree.el`, `ol-crate.el` and `evil-crate.el` are secondary files; package-lint rejects a dependency line outside the main file.
- Paint a detail face through `list-cell` or a typed value; `list-detail` keeps both `face` and `font-lock-face` on every line.
- Guard a JSON `:null` inside the `when-let*` binding, not in the body. `string-replace` errors on `:null`.
- Do not use `let-alist` on parsed JSON. It expands to `assq`, and `json-parse-buffer` answers hash tables.
- Mark a pure function `(declare (pure t) (side-effect-free t))`. A function that reads a defcustom or a buffer-local takes `side-effect-free` alone. A function that writes a cache takes neither.
- Declare a name from an optional dependency with a value-less `(defvar ...)` or a `declare-function`. A value would replace the real default.

## Conventions

- Prefix: `crate-` for a command or an autoload, `crate--` for an internal, one prefix per file.
- Docstring: keep one line when the name says it. Keep the facts that the code does not show, such as a measurement, a format, an invariant or an external quirk.
- In `lexical-binding: t`, `let` evaluates every init form in the outer scope. Use `let*` when one binding depends on an earlier one.
- Put a helper that only a mode body calls in a `cl-labels` closure. A detail map builder stays at top level, because `crate-detail-row` and the tests call it.
- Use a `defconst` for a non-configurable string that several places share.
- Insert an empty line before a section that follows another section.
- A Nix doc comment starts with `/**` before the documented node and carries a CommonMark body (RFC 145). A `#` comment explains the implementation.

## Testing

- One `<unit>-test.el` per source unit. The checkPhase loads them through a `test/*-test.el` glob, so a new suite needs no Nix edit.
- `test/crate-test-helper.el` holds the shared fixtures. Its name must not match the glob.
- A behavior change ships a test in the suite of the unit.
- Mock `sqlite-select` and `sqlite-execute` together, because `crate--match-names` sets a pragma first.
- Do not `cl-letf` a `defsubst` such as `tabulated-list-get-id`. A byte-compiled caller carries its own copy.
- Assert on the tree and the table data, not on the buffer text. Read a section through `crate-test--section`, a browse row through `list-mode-visible-rows` or `crate-test--browse-keys`, and a detail value through `list-value-at-point`.
- Regenerate `test/fixtures/harness.structure.txt` with `NO_COLOR=1 cargo-modules structure --lib` in the fixture directory after an edit to that crate.

## Dependencies

| dependency | required? | why |
|---|---|---|
| Emacs 31.1 | required | `incf`, plus `json-parse-buffer`, `with-memoization`, `string-replace`, `cl-labels` |
| magit-section | required | the detail tree, its folds and section motions |
| list-mode | required | the detail map renderer, typed values, and the browse and tree tables |
| bookmark | required | built-in, crate and tree bookmarks |
| goto-addr | required | links the URLs of a detail buffer |
| cargo | optional | `cargo metadata` for a local crate, `cargo doc` for its tree |
| rustc | optional | JSON output of a local `cargo doc` |
| nix | optional | rustdoc JSON of a database crate |
| org | optional | the `crate:` link type in `ol-crate.el` |
| evil | optional | the key layer in `evil-crate.el` |
| embark | optional | export, candidate actions, file and URL target finders |
| browse-url | optional | the crates.io URL handler |
| tired | optional | shortens a `list-path` value in `list-mode-value` |
| buffer-url | optional | shortens a `url` value in `list-mode-value`, and the crate detail page in `crate-buffer-url.el` |

`packageRequires` names `magit-section` and the `list-mode` flake
input. An optional package reaches the load path of the dev shell and
of the test run, never of the build.

## Workflow

- Commit messages: one imperative line. Prefix `unit:` when the change touches one unit, for example `crate-tree: name the cause of a failed build`.
- The README screenshot stays out of git. `nix build .#screenshot` writes it and `packages.gitrepo` holds the branch that the README links to.
- The version comes from `self.sourceInfo.lastModifiedDate`. Do not bump it by hand.
