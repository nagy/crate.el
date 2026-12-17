# crate.el — Browse Rust Crates in Emacs

A text-based, Emacs-native equivalent of docs.rs, backed by a local
crates.io SQLite database with on-demand rustdoc builds via Nix.

## Language

**Crate**:
A Rust package published on crates.io, identified by name.
_Avoid_: Package, library, project

**Crate metadata**:
Name, description, homepage, repository, version, and other fields from
the crates.io SQLite database. Always available once the database is
loaded — no build required.

**Local crate**:
A Rust crate that lives in a directory with a `Cargo.toml` and has no
row in the crates.io database. Its metadata comes from
`cargo metadata --no-deps`, and `crate-visit-directory` opens it.
_Avoid_: Path dependency, workspace crate, unpublished crate

**Crate record**:
The `crate-record` object in `crate-data` that one detail buffer reads.
`crate-record-from-row` builds one from a database row, and
`crate-record-from-cargo` builds one from `cargo metadata` for a local
crate, so one detail map builder serves both sources.

**Dependency row**:
One `crate-dependency` object of the Dependencies section.
`crate-dependency-name`, `crate-dependency-req`, `crate-dependency-kind`
and `crate-dependency-optional` hold the database columns, and
`crate-dependency-source` holds a `(KIND . TARGET)` spec for a path or
a git dependency.

**Module tree**:
The hierarchy of public items within a crate — modules, structs, traits,
functions, macros, etc. Extracted from rustdoc JSON.

**Crate docs**:
Full rustdoc output — module tree, type signatures, and docstrings.
Built on-demand via Nix + crane + nightly rustc.

**Doc summary**:
The first sentence of a rustdoc item's documentation string. Rendered
after leaf items in the module tree.

**Detail buffer**:
The read-only buffer that one crate opens in, named `Crate: <name>` and
rendered by `crate--render`. `crate-mode` derives from `list-detail-mode`
and prints the detail map of a `crate-detail-row`.
_Avoid_: Page, view

**Detail map**:
The ordered alist that `list-row-details` answers for a `crate-detail-row`.
A container map value is a section, a scalar is a field, and a sequence
joins its elements.

**Section**:
One collapsible region of a detail buffer, carried by a `magit-section`
object whose value is the key path of the map entry. The groups are
Dependencies, Dependents, Modules and Structure, and every module-tree
item is a nested map entry.

**Field**:
One line of a detail buffer that shows a scalar value of the crate
metadata, such as Version or Downloads. Its map key is the label from
`crate-detail-fields`.
_Avoid_: Property, attribute

**Typed value**:
A value that knows its text, face, action and `thing-at-point` form: a
`url` record, a `list-path`, a `list-link` or a `crate-link`, beside the
plain strings, numbers and face runs that `list-value-text` prints.
