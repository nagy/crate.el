# Render detail buffers and tables through list-mode

We derive `crate-mode` from `list-detail-mode` and build its buffer from
the map that `crate-detail-row` answers through `list-row-details`.
`crate-browse-mode` derives from `list-mode` with `crate-browse-row`.
Values are typed (`url`, `list-path`, `list-link`, `crate-link`) and
sections follow the map shape, so the library owns point keeping, folds,
row visit, sorting, column fit and refresh.

## Considered Options

- **Keep the hand-written `magit-section` tree.** It worked, but it
  duplicated the detail renderer, the typed values and the point keeping
  that `list-mode` now owns, and a section hook forced every section to
  insert text by hand.
- **Keep `crate-browse-mode` on `tabulated-list-mode`.** The table would
  retain a second column fit, row and refresh implementation beside
  `list-mode`.

## Consequences

- `crate-detail-fields` still orders the metadata fields; Dependencies,
  Dependents, Modules and Structure are fixed sections. There is no
  section hook to reorder them.
- A detail entry and a module-tree item are `magit-section` sections
  keyed by their map key path, so point and folds survive a reprint.
- Dependencies and dependents are `crate-link` values, URLs are `url`
  records and paths are `list-path` records, so `RET`, `thing-at-point`
  and Embark read the real value.
- `crate-browse-row` answers the `list-mode` row generics; `list-mode`
  owns the sort, the column fit and the refresh. The browse bookmark
  stores the sort key and manual width deltas.
