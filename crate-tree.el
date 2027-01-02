;;; crate-tree.el --- Rust crate structure as a table -*- lexical-binding: t -*-

;; Copyright (C) 2025-2026  Daniel Nagy

;; This file is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as
;; published by the Free Software Foundation, either version 3 of the
;; License, or (at your option) any later version.

;; This file is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU Affero General Public License for more details.

;; You should have received a copy of the GNU Affero General Public
;; License along with this file.  If not, see
;; <https://www.gnu.org/licenses/>.

;;; Commentary:

;; The item structure of one crate, built from rustdoc JSON.
;;
;; The tree answers the same question as `cargo-modules structure':
;; which item lives in which module, with what kind and what
;; visibility.  Rustdoc JSON adds the span, the doc comment and the
;; attributes of every item.
;;
;; Item keys name a row and carry the item kind and trait impl, so
;; duplicate names stay unique and a fold keyed by a key survives a
;; refresh.
;;
;; The table derives from `list-mode': one `crate-tree-row' wraps one
;; parsed item and answers the row generics, and the library owns the
;; walk, the sibling sort, the column fitting and the expansion state.
;; `crate-tree--folded' stays the one view state that the mode owns,
;; because a rebuild builds the rows again and the library remembers
;; expansion by key path alone.
;;
;; The parser keeps source order.  `crate-tree--structure-text' sorts
;; each sibling list by name and prints the `cargo-modules' format, so
;; a test compares the two tools line by line.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'thingatpt)
(require 'list-mode)
(require 'crate)

(declare-function browse-url "browse-url" (url &rest args))
(declare-function list-mode-evil-mode "list-mode-evil" (&optional arg))

;;; Items

(cl-defstruct (crate-tree-item (:constructor crate-tree-item--create))
  "One item of a crate structure tree.
PATH is the display path, and KEY is the unique row identity, which
also carries the item kind and the trait impl of an associated item."
  path
  key
  name
  kind
  kind-word
  vis-word
  span
  docs
  attrs
  deprecation
  children)

;;; Parsing

(defconst crate-tree--min-format 57
  "Oldest rustdoc JSON `format_version' that this parser reads.
Format 57 came with rustc 1.97 and format 61 with rustc 1.99, and
both parse the fixture crate the same way.  The field set moves
between releases, so the gate stays a range and an unknown number
refuses to parse instead of failing halfway.")

(defconst crate-tree--max-format 61
  "Newest rustdoc JSON `format_version' that this parser reads.")

(defconst crate-tree--structure-kinds
  '(module struct union enum trait type-alias function)
  "Item kinds that `cargo-modules structure' prints.")

(defun crate-tree--id-key (id)
  "Return ID as the string key that the rustdoc index uses."
  (if (integerp id)
      (number-to-string id)
    (number-to-string (floor id))))

(defun crate-tree--ids (value)
  "Return VALUE as a list of item ids.
`json-parse-buffer' answers a JSON array as a vector, and JSON null
as `:null'."
  (cond ((vectorp value) (append value nil))
        ((consp value) value)))

(defun crate-tree--json-item (index id)
  "Return the rustdoc item that INDEX holds under ID."
  (when (numberp id)
    (gethash (crate-tree--id-key id) index)))

(defun crate-tree--json-key (value)
  "Return a canonical string key for JSON VALUE."
  (declare (pure t) (side-effect-free t))
  (cond
   ((hash-table-p value)
    (let (parts)
      (maphash (lambda (key item)
                 (push (concat (format "%S" key) "="
                               (crate-tree--json-key item))
                       parts))
               value)
      (concat "{" (mapconcat #'identity (sort parts #'string<) ",") "}")))
   ((vectorp value)
    (concat "[" (mapconcat #'crate-tree--json-key value ",") "]"))
   ((consp value)
    (concat "(" (mapconcat #'crate-tree--json-key value ",") ")"))
   ((eq value :null) "null")
   ((eq value t) "true")
   ((stringp value) (format "%S" value))
   ((numberp value) (number-to-string value))
   ((null value) "null")
   (t (format "%S" value))))

(defun crate-tree--path-entry (paths id)
  "Return the entry of PATHS for ID."
  (declare (pure t) (side-effect-free t))
  (when (and (hash-table-p paths) (numberp id))
    (gethash (crate-tree--id-key id) paths)))

(defun crate-tree--ref-name (paths ref)
  "Return the canonical name in PATHS of REF."
  (declare (pure t) (side-effect-free t))
  (when (hash-table-p ref)
    (let* ((id (gethash "id" ref))
           (entry (crate-tree--path-entry paths id))
           (segments (and (hash-table-p entry) (gethash "path" entry))))
      (cond
       ((and (or (vectorp segments) (consp segments))
             (> (length segments) 0))
        (mapconcat #'identity segments "::"))
       ((stringp (gethash "path" ref))
        (gethash "path" ref))
       (t (crate-tree--json-key ref))))))

(defun crate-tree--arg-key (paths arg)
  "Return a canonical key from PATHS for the generic argument ARG."
  (declare (pure t) (side-effect-free t))
  (if (not (hash-table-p arg))
      (crate-tree--json-key arg)
    (let ((type (gethash "type" arg))
          (lifetime (gethash "lifetime" arg))
          (constant (gethash "const" arg)))
      (cond
       ((hash-table-p type) (crate-tree--type-key paths type))
       ((stringp lifetime) (concat "'" lifetime))
       ((and constant (not (eq constant :null)))
        (crate-tree--json-key constant))
       ((gethash "infer" arg) "_")
       (t (crate-tree--json-key arg))))))

(defun crate-tree--args-key (paths args)
  "Return a canonical key from PATHS for the generic arguments ARGS."
  (declare (pure t) (side-effect-free t))
  (cond
   ((or (null args) (eq args :null)) "")
   ((not (hash-table-p args)) (crate-tree--json-key args))
   (t
    (let ((angle (gethash "angle_bracketed" args))
          (paren (gethash "parenthesized" args)))
      (cond
       ((hash-table-p angle)
        (let* ((items (crate-tree--ids (gethash "args" angle)))
               (constraints (crate-tree--ids
                             (gethash "constraints" angle)))
               (inner (mapconcat (lambda (arg)
                                   (crate-tree--arg-key paths arg))
                                 items ","))
               (where (if constraints
                          (concat " where "
                                  (crate-tree--json-key constraints))
                        "")))
          (concat "<" inner where ">")))
       ((hash-table-p paren)
        (let* ((inputs (crate-tree--ids (gethash "inputs" paren)))
               (output (gethash "output" paren)))
          (format "(%s)%s"
                  (mapconcat (lambda (arg)
                               (crate-tree--arg-key paths arg))
                             inputs ",")
                  (if (hash-table-p output)
                      (concat " -> " (crate-tree--type-key paths output))
                    ""))))
       (t (concat "<" (crate-tree--json-key args) ">")))))))

(defun crate-tree--type-key (paths type)
  "Return a canonical key from PATHS for the rustdoc type TYPE."
  (declare (pure t) (side-effect-free t))
  (cond
   ((not (hash-table-p type))
    (if (eq type :null) "" (crate-tree--json-key type)))
   ((hash-table-p (gethash "resolved_path" type))
    (let ((path (gethash "resolved_path" type)))
      (concat (or (crate-tree--ref-name paths path) "?")
              (crate-tree--args-key paths (gethash "args" path)))))
   ((stringp (gethash "generic" type)) (gethash "generic" type))
   ((stringp (gethash "primitive" type)) (gethash "primitive" type))
   ((hash-table-p (gethash "borrowed_ref" type))
    (let* ((ref (gethash "borrowed_ref" type))
           (lifetime (gethash "lifetime" ref))
           (mutable (eq t (gethash "is_mutable" ref))))
      (format "&%s%s%s"
              (if (stringp lifetime) (concat lifetime " ") "")
              (if mutable "mut " "")
              (crate-tree--type-key paths (gethash "type" ref)))))
   ((hash-table-p (gethash "raw_pointer" type))
    (let ((pointer (gethash "raw_pointer" type)))
      (format "*%s %s"
              (if (eq t (gethash "is_mutable" pointer)) "mut" "const")
              (crate-tree--type-key paths (gethash "type" pointer)))))
   ((or (vectorp (gethash "tuple" type))
        (consp (gethash "tuple" type)))
    (format "(%s)"
            (mapconcat (lambda (item)
                         (crate-tree--type-key paths item))
                       (crate-tree--ids (gethash "tuple" type))
                       ", ")))
   ((hash-table-p (gethash "slice" type))
    (format "[%s]" (crate-tree--type-key paths (gethash "slice" type))))
   ((hash-table-p (gethash "array" type))
    (let ((array (gethash "array" type)))
      (format "[%s; %s]"
              (crate-tree--type-key
               paths (or (gethash "type" array)
                         (gethash "type_" array)))
              (crate-tree--json-key (gethash "len" array)))))
   ((hash-table-p (gethash "qualified_path" type))
    (let ((path (gethash "qualified_path" type)))
      (format "<%s as %s>::%s%s"
              (crate-tree--type-key paths (gethash "self_type" path))
              (or (crate-tree--ref-name paths (gethash "trait" path)) "?")
              (or (gethash "name" path) "?")
              (crate-tree--args-key paths (gethash "args" path)))))
   ((gethash "infer" type) "_")
   (t (crate-tree--json-key type))))

(defun crate-tree--impl-owner (paths impl)
  "Return from PATHS the semantic owner segment of trait IMPL, or nil."
  (declare (pure t) (side-effect-free t))
  (let ((trait (gethash "trait" impl)))
    (when (hash-table-p trait)
      (format "impl %s%s for %s"
              (or (crate-tree--ref-name paths trait) "?")
              (crate-tree--args-key paths (gethash "args" trait))
              (crate-tree--type-key paths (gethash "for" impl))))))

(defun crate-tree--inner-key (item)
  "Return the variant name of the `inner' object of ITEM."
  (when-let* ((inner (gethash "inner" item))
              ((hash-table-p inner)))
    (car (hash-table-keys inner))))

(defun crate-tree--kind (inner-key)
  "Return the item kind symbol for INNER-KEY."
  (intern (string-replace "_" "-" inner-key)))

(defun crate-tree--function-word (function)
  "Return the kind word of a function whose object is FUNCTION."
  (let* ((header (gethash "header" function))
         (header (if (hash-table-p header) header (make-hash-table)))
         (modifiers
          (delq nil
                (list (and (eq t (gethash "is_async" header)) "async")
                      (and (eq t (gethash "is_unsafe" header)) "unsafe")
                      (and (eq t (gethash "is_const" header)) "const")))))
    (mapconcat #'identity (append modifiers '("fn")) " ")))

(defun crate-tree--kind-word (kind object root-p)
  "Return the display word of an item of KIND whose object is OBJECT.
ROOT-P marks the crate root, which `cargo-modules' calls a crate
and not a module."
  (pcase kind
    ('module (if root-p "crate" "mod"))
    ('function (crate-tree--function-word object))
    ('trait (if (eq t (gethash "is_unsafe" object))
                "unsafe trait"
              "trait"))
    ('type-alias "type")
    ('constant "const")
    ('assoc-const "const")
    ('assoc-type "type")
    ('struct-field "field")
    ('variant "variant")
    ('proc-macro "proc macro")
    ('struct "struct")
    ('union "union")
    ('enum "enum")
    ('static "static")
    ('macro "macro")
    ('use "use")
    (_ (symbol-name kind))))

(defun crate-tree--visibility-word (visibility containing parent trait-impl-p)
  "Return the visibility word of an item.
VISIBILITY is the rustdoc value: \"public\", \"crate\", \"default\" or
a `restricted' object.  CONTAINING and PARENT name the module that
holds the item and the module above it, in the `::a::b' form that
rustdoc uses for a restricted path.  TRAIT-IMPL-P marks a member of
a trait implementation, whose effective visibility rustdoc leaves
implicit and `cargo-modules' prints as `pub(crate)'."
  (cond
   ((equal visibility "public") "pub")
   ((equal visibility "crate") "pub(crate)")
   ((equal visibility "default") (if trait-impl-p "pub(crate)" "pub(self)"))
   ((hash-table-p visibility)
    (let* ((restricted (gethash "restricted" visibility))
           (path (and (hash-table-p restricted) (gethash "path" restricted))))
      (cond
       ((equal path containing) "pub(self)")
       ((equal path parent) "pub(super)")
       ((and (stringp path) (string-prefix-p "::" path))
        (format "pub(in crate%s)" path))
       (t "pub(self)"))))
   (t "pub(self)")))

(defun crate-tree--span (item)
  "Return (FILENAME LINE) of ITEM, or nil.
An impl item carries no span, and the members of that impl carry
one."
  (when-let* ((span (gethash "span" item))
              ((hash-table-p span))
              (filename (gethash "filename" span))
              (begin (gethash "begin" span))
              ((vectorp begin)))
    (list filename (aref begin 0))))

(defun crate-tree--doc-summary (docs)
  "Return the first sentence of DOCS on one line, or nil."
  (when (and (stringp docs)
             (not (string-empty-p (string-trim docs))))
    (let ((text (string-trim (string-replace "\n" " " docs))))
      (string-trim
       (or (when-let* ((dot (string-search ". " text)))
             (substring text 0 (1+ dot)))
           text)))))

(defun crate-tree--attrs (item)
  "Return the attributes of ITEM as strings."
  (let ((attrs (gethash "attrs" item)))
    (delq nil
          (mapcar (lambda (attr)
                    (cond ((stringp attr) attr)
                          ((hash-table-p attr) (gethash "other" attr))))
                  (crate-tree--ids attrs)))))

(defun crate-tree--deprecation (item)
  "Return the deprecation note of ITEM, or nil."
  (when-let* ((deprecation (gethash "deprecation" item))
              ((hash-table-p deprecation))
              (note (gethash "note" deprecation))
              ((not (eq note :null))))
    note))

(defun crate-tree--module-scope (path)
  "Return the rustdoc path of the module that PATH names.
PATH starts with the crate name, and rustdoc writes a scope as
`::api::net' with no crate name.  The crate root answers an empty
string."
  (if-let* ((rest (cdr path)))
      (concat "::" (mapconcat #'identity rest "::"))
    ""))

(defun crate-tree--field-ids (kind)
  "Return the field ids of a struct or union KIND object."
  (cond
   ((hash-table-p kind)
    (or (crate-tree--ids (gethash "tuple" kind))
        (let ((plain (gethash "plain" kind)))
          (and (hash-table-p plain)
               (crate-tree--ids (gethash "fields" plain))))
        (crate-tree--ids (gethash "fields" kind))))
   (t nil)))

(defun crate-tree--impl-entries (index paths inner)
  "Return child entries from INDEX, using PATHS, for INNER.
Each entry is (ID TRAIT-IMPL-P OWNER), where OWNER names the trait
impl that holds the child.  A synthetic impl and a blanket impl
drop, because rustdoc writes one for every type and
`cargo-modules' prints none of them.  A derived impl drops too:
rustdoc tags it with `automatically_derived', and its `clone' or
`fmt' method says nothing that the type does not.  A trait impl
that the crate writes itself stays: `cargo-modules' shows its
methods under the type."
  (let (entries)
    (dolist (impl-id (crate-tree--ids (gethash "impls" inner)))
      (when-let* ((impl-item (crate-tree--json-item index impl-id))
                  (impl (gethash "impl" (gethash "inner" impl-item)))
                  ((hash-table-p impl))
                  ((not (eq t (gethash "is_synthetic" impl))))
                  ((not (member "automatically_derived"
                                (crate-tree--attrs impl-item))))
                  (blanket (gethash "blanket_impl" impl))
                  ((or (null blanket) (eq blanket :null))))
        (let* ((trait (gethash "trait" impl))
               (trait-p (and (hash-table-p trait) t))
               (owner (and trait-p (crate-tree--impl-owner paths impl))))
          (dolist (child-id (crate-tree--ids (gethash "items" impl)))
            (push (list child-id trait-p owner) entries)))))
    (nreverse entries)))

(defun crate-tree--child-entries (index paths kind inner)
  "Return child entries of an item.
Each entry is (ID TRAIT-IMPL-P OWNER).  INDEX holds the rustdoc item
table, PATHS its `paths' table, KIND names the item kind and INNER
holds its rustdoc object, with the kind key already removed."
  (let ((direct
         (pcase kind
           ('module (crate-tree--ids (gethash "items" inner)))
           ('trait (crate-tree--ids (gethash "items" inner)))
           ('enum (crate-tree--ids (gethash "variants" inner)))
           ('struct (crate-tree--field-ids (gethash "kind" inner)))
           ('union (crate-tree--field-ids inner)))))
    (append (mapcar (lambda (id) (list id nil nil)) direct)
            (when (memq kind '(struct union enum))
              (crate-tree--impl-entries index paths inner)))))

(defun crate-tree--items (json)
  "Return the root `crate-tree-item' of the rustdoc document JSON.
Answer nil when JSON is not a rustdoc document.  Signal a
`user-error' when the document names a format version that this
parser does not read.

The walk builds every item path from the names of its parents and a
unique item key from the path, kind and trait impl, because
rustdoc's `paths' table lists no associated item and so names no
impl method and no trait member."
  (when (hash-table-p json)
    (let ((version (gethash "format_version" json)))
      (when (and version
                 (not (and (integerp version)
                           (<= crate-tree--min-format version)
                           (<= version crate-tree--max-format))))
        (user-error "Rustdoc JSON format %s is not supported" version))
      (let ((index (gethash "index" json))
            (paths (gethash "paths" json))
            (seen (make-hash-table :test #'equal)))
        (when (hash-table-p index)
          (cl-labels
              ((claim-key (base item id)
                 (let ((key base)
                       (round 0)
                       (id-part (if (numberp id)
                                    (crate-tree--id-key id)
                                  "dup")))
                   (while (gethash key seen)
                     (setq round (1+ round))
                     (let ((span (crate-tree--span item)))
                       (setq key
                             (cond
                              ((= round 1)
                               (if span
                                   (format "%s@%s:%s" base
                                           (car span) (cadr span))
                                 base))
                              ((= round 2)
                               (format "%s#%s" base id-part))
                              (t
                               (format "%s#%s-%d" base id-part round))))))
                   (puthash key t seen)
                   key))
               (walk (item path parent-key containing parent root-p
                           trait-impl-p owner id)
                 (let* ((inner-key (crate-tree--inner-key item))
                        (object (and inner-key
                                     (gethash inner-key (gethash "inner" item))))
                        (kind (and inner-key (crate-tree--kind inner-key)))
                        (name (or (let ((value (gethash "name" item)))
                                   (unless (eq value :null) value))
                                 ;; A `use' item carries its name in
                                 ;; its own object.
                                 (and (eq kind 'use)
                                      (hash-table-p object)
                                      (gethash "name" object))))
                        (child-containing
                         (if (eq kind 'module)
                             (crate-tree--module-scope path)
                           containing))
                        (child-parent
                         (if (eq kind 'module) containing parent))
                        (segment (format "%s:%s" kind name))
                        (base-key (if parent-key
                                      (concat parent-key
                                              (if owner
                                                  (concat "/" owner)
                                                "")
                                              "/" segment)
                                    segment))
                        (key (claim-key base-key item id)))
                   (crate-tree-item--create
                    :path (mapconcat #'identity path "::")
                    :key key
                    :name name
                    :kind kind
                    :kind-word (crate-tree--kind-word kind object root-p)
                    :vis-word (crate-tree--visibility-word
                               (gethash "visibility" item)
                               containing parent trait-impl-p)
                    :span (crate-tree--span item)
                    :docs (crate-tree--doc-summary (gethash "docs" item))
                    :attrs (crate-tree--attrs item)
                    :deprecation (crate-tree--deprecation item)
                    :children
                    (delq nil
                          (mapcar
                           (lambda (entry)
                             (when-let* ((child (crate-tree--json-item
                                                 index (car entry)))
                                         (child-name
                                          (or (let ((value (gethash "name" child)))
                                                (unless (eq value :null) value))
                                              (let ((inner (gethash "use"
                                                                    (gethash "inner" child))))
                                                (and (hash-table-p inner)
                                                     (gethash "name" inner))))))
                               (walk child (append path (list child-name))
                                     key child-containing child-parent nil
                                     (nth 1 entry) (nth 2 entry)
                                     (car entry))))
                           (crate-tree--child-entries
                            index paths kind object)))))))
            (when-let* ((root (crate-tree--json-item index (gethash "root" json)))
                        (root-name (gethash "name" root)))
              (walk root (list root-name) nil "" nil t nil nil
                    (gethash "root" json)))))))))

;;; Buffer state

(defvar-local crate-tree--root nil
  "Root item of the tree that the buffer shows.")

(defvar-local crate-tree--name nil
  "Name of the crate that the buffer shows.")

(defvar-local crate-tree--directory nil
  "Directory of the crate source, or nil for a crate with no source.")

(defvar-local crate-tree--source-root nil
  "Directory that the source names of the tree are relative to.
A local tree names the crate or the workspace root, and a database
tree names the vendored crate in the Nix store.  The mode sets
`default-directory' to it, so ffap and `find-file-at-point' resolve
the Location cell.")

(defvar-local crate-tree--folded nil
  "Hash set of the item keys that are folded.")

(defvar-local crate-tree--kinds nil
  "Item kinds that the table shows.")

(defvar-local crate-tree--public-only nil
  "When non-nil, the table shows only items of public visibility.")

(defvar-local crate-tree--focus nil
  "Regexp that keeps the matching subtree, or nil for no focus.")

(defvar-local crate-tree--max-depth nil
  "Deepest row that the table shows, or nil for every depth.")

(defvar-local crate-tree--reverse nil
  "When non-nil, the table reverses each sibling list in source order.
A column sort takes its direction from `list-mode-set-sort', so this
flag decides the order only while no column sorts.")

(defvar-local crate-tree--keep-cache nil
  "Hash table of the filter answers of one print.")

(defvar-local crate-tree--pending-row nil
  "Key that the next print puts point on, or nil.
A bookmark jump sets it, because a build that still runs leaves no
row to move to at once.")

;;; Rows

(defconst crate-tree--default-kinds
  '(module struct union enum trait type-alias function)
  "Kinds that a tree shows before a filter command runs.
The set matches what `cargo-modules structure' prints.")

(cl-defstruct (crate-tree-row (:include list-row)
                              (:constructor crate-tree-row--create))
  "Row that prints one item of the crate structure.
ITEM is the parsed item, INSIDE is non-nil when the item or an
ancestor matches `crate-tree--focus', which shows the whole subtree
below the match whatever its kind and visibility, and DEPTH is the
number of rows above it."
  item
  inside
  depth)

(cl-defstruct (crate-tree-status-row
               (:include list-row)
               (:constructor crate-tree-status-row--create))
  "Row that names why the table holds no item.
MESSAGE is the line that `crate-tree--status-message' answers."
  message)

(defun crate-tree--item-key (item)
  "Return the unique row key of ITEM."
  (declare (pure t) (side-effect-free t))
  (or (crate-tree-item-key item) (crate-tree-item-path item)))

(defun crate-tree--folded-p (item)
  "Return non-nil when ITEM is folded."
  (declare (side-effect-free t))
  (and crate-tree--folded
       (gethash (crate-tree--item-key item) crate-tree--folded)))

(defun crate-tree--focus-match-p (item)
  "Return non-nil when the path of ITEM matches `crate-tree--focus'."
  (declare (side-effect-free t))
  (and crate-tree--focus
       (string-match-p crate-tree--focus (crate-tree-item-path item))))

(defun crate-tree--item-pass-p (item)
  "Return non-nil when ITEM passes the kind and visibility filters."
  (declare (side-effect-free t))
  (and (memq (crate-tree-item-kind item) crate-tree--kinds)
       (or (not crate-tree--public-only)
           (equal (crate-tree-item-vis-word item) "pub"))))

(defun crate-tree--memo (key function)
  "Return the answer of KEY, which FUNCTION computes once per print."
  (let ((cached (gethash key crate-tree--keep-cache :unset)))
    (if (not (eq cached :unset))
        cached
      (let ((answer (funcall function)))
        (puthash key answer crate-tree--keep-cache)
        answer))))

(defun crate-tree--subtree-pass-p (item)
  "Return non-nil when ITEM or a descendant passes the item filters."
  (crate-tree--memo
   (list 'pass (crate-tree--item-key item))
   (lambda ()
     (or (crate-tree--item-pass-p item)
         (seq-some #'crate-tree--subtree-pass-p
                   (crate-tree-item-children item))))))

(defun crate-tree--focus-keep-p (item)
  "Return non-nil when ITEM or a descendant matches the focus."
  (crate-tree--memo
   (list 'focus (crate-tree--item-key item))
   (lambda ()
     (or (crate-tree--focus-match-p item)
         (seq-some #'crate-tree--focus-keep-p
                   (crate-tree-item-children item))))))

(defun crate-tree--keep-p (item inside)
  "Return non-nil when ITEM shows below INSIDE.
INSIDE is non-nil when an ancestor matches the focus, which shows the
whole subtree below it.  Otherwise ITEM shows when it or a descendant
passes the item filters, and the focus, if one is set, matches it or
a descendant.  A match keeps its ancestors as context, and the answers
cache for one print."
  (or inside
      (and (crate-tree--subtree-pass-p item)
           (or (null crate-tree--focus)
               (crate-tree--focus-keep-p item)))))

(defun crate-tree--row (item inside depth)
  "Return the table row of ITEM.
INSIDE is non-nil when an ancestor of ITEM matches the focus, and
DEPTH is the number of rows above the item.  A row starts expanded
unless `crate-tree--folded' holds it, and a leaf starts collapsed so
that the walk never asks a leaf for children."
  (crate-tree-row--create
   :key (crate-tree--item-key item)
   :expandable (and (crate-tree-item-children item) t)
   :expanded (and (crate-tree-item-children item)
                  (not (crate-tree--folded-p item)))
   :item item
   :inside (or inside (crate-tree--focus-match-p item))
   :depth depth))

(defun crate-tree--child-rows (row)
  "Return the rows that ROW shows below it.
A row at `crate-tree--max-depth' shows no child, an item whose
subtree holds a match keeps its place, and a reversed source order
flips the sibling list."
  (let ((depth (crate-tree-row-depth row)))
    (when (or (null crate-tree--max-depth)
              (< depth crate-tree--max-depth))
      (let ((inside (crate-tree-row-inside row))
            children)
        (dolist (child (crate-tree-item-children (crate-tree-row-item row)))
          (when (crate-tree--keep-p child inside)
            (push (crate-tree--row child inside (1+ depth)) children)))
        (setq children (nreverse children))
        (if (and crate-tree--reverse (null (list-mode-sort-key)))
            (nreverse children)
          children)))))

(defun crate-tree--reconcile-folds ()
  "Make `crate-tree--folded' agree with the rows of the last print.
A fold command of `list-mode' that this mode did not invoke, such as
the context menu or `list-mode-expand-all', changes the row state
alone, so the mode reads it back before a rebuild drops the rows.  A
row that the base demoted, because the depth limit or a filter hid
its children, keeps the fold that the user chose."
  (cl-labels
      ((walk (rows)
         (dolist (row rows)
           (when (crate-tree-row-p row)
             (let ((item (crate-tree-row-item row)))
               (when (and (crate-tree-item-children item)
                          (list-row-expandable row))
                 (let ((key (crate-tree--item-key item)))
                   (if (list-row-expanded row)
                       (remhash key crate-tree--folded)
                     (puthash key t crate-tree--folded)))))
             (when (consp (list-row-child-rows row))
               (walk (list-row-child-rows row)))))))
    (walk list-mode-rows)))

(defun crate-tree--top-row ()
  "Return the one top-level row of the table."
  (if crate-tree--root
      (crate-tree--row crate-tree--root nil 0)
    (crate-tree-status-row--create
     :key :status
     :message (crate-tree--status-message))))

(defun crate-tree--row-item-name (row)
  "Return the name of ROW, or an empty string."
  (declare (pure t) (side-effect-free t))
  (or (crate-tree-item-name (crate-tree-row-item row)) ""))

(defun crate-tree--sort-name-less-p (left right)
  "Return non-nil when the name of LEFT sorts before the name of RIGHT."
  (declare (pure t) (side-effect-free t))
  (string< (crate-tree--row-item-name left)
           (crate-tree--row-item-name right)))

(defun crate-tree--sort-kind-less-p (left right)
  "Return non-nil when the kind of LEFT sorts before the kind of RIGHT."
  (declare (pure t) (side-effect-free t))
  (string< (crate-tree-item-kind-word (crate-tree-row-item left))
           (crate-tree-item-kind-word (crate-tree-row-item right))))

(defun crate-tree--sort-visibility-less-p (left right)
  "Return non-nil when the visibility of LEFT sorts before RIGHT."
  (declare (pure t) (side-effect-free t))
  (string< (crate-tree-item-vis-word (crate-tree-row-item left))
           (crate-tree-item-vis-word (crate-tree-row-item right))))

(cl-defmethod list-row-key ((row crate-tree-row))
  "Return the unique item key of ROW."
  (crate-tree--item-key (crate-tree-row-item row)))

(cl-defmethod list-row-children ((row crate-tree-row))
  "Return the child rows of ROW that the filters show."
  (crate-tree--child-rows row))

(cl-defmethod list-row-visit ((row crate-tree-row))
  "Open the source of ROW."
  (crate-tree--visit-item (crate-tree-row-item row)))

(cl-defmethod list-row-cells ((row crate-tree-row) _columns)
  "Return the cells of ROW: name, kind, visibility, location and docs."
  (let ((item (crate-tree-row-item row)))
    (vector (crate-tree--name-cell item (list-row-expanded row))
            (crate-tree-item-kind-word item)
            (crate-tree-item-vis-word item)
            (crate-tree--location-cell item)
            (or (crate-tree-item-docs item) ""))))

(cl-defmethod list-row-cell-faces ((row crate-tree-row))
  "Paint the name of the module ROW in `crate-tree-module-name'."
  (when (eq (crate-tree-item-kind (crate-tree-row-item row)) 'module)
    '(("Name" . crate-tree-module-name))))

(cl-defmethod list-row-cells ((row crate-tree-status-row) _columns)
  "Return the message of ROW in the name column.
A fitted Name column cuts a long reason, so the cell keeps the whole
line as `help-echo'."
  (let ((message (crate-tree-status-row-message row)))
    (vector (propertize message 'help-echo message))))

(cl-defmethod list-row-cell-faces ((row crate-tree-status-row))
  "Paint the message of ROW in `shadow'."
  (ignore row)
  '(("Name" . shadow)))

(cl-defmethod list-row-visit ((row crate-tree-status-row))
  "Report that ROW names no item to visit."
  (user-error "%s" (crate-tree-status-row-message row)))

;;; The `cargo-modules structure' format

(defun crate-tree--structure-print-p (item)
  "Return non-nil when `cargo-modules structure' prints ITEM."
  (and (memq (crate-tree-item-kind item) crate-tree--structure-kinds)
       (crate-tree-item-name item)))

(defun crate-tree--structure-descend-p (item)
  "Return non-nil when `cargo-modules structure' prints the children of ITEM.
A trait prints no member, and a nested `use' prints nothing at all."
  (not (memq (crate-tree-item-kind item) '(trait use))))

(defun crate-tree--structure-sort (items)
  "Return ITEMS sorted by name, the `cargo-modules' order.
The sort is stable, so two items of one name keep source order."
  (sort (copy-sequence items)
        (lambda (first second)
          (string< (or (crate-tree-item-name first) "")
                   (or (crate-tree-item-name second) "")))))

(defun crate-tree--structure-children (item prefix)
  "Return the children of ITEM rendered below PREFIX."
  (if (not (crate-tree--structure-descend-p item))
      ""
    (let* ((children (crate-tree--structure-sort
                      (seq-filter #'crate-tree--structure-print-p
                                  (crate-tree-item-children item))))
           (last-index (1- (length children))))
      (cl-loop for child in children
               for index from 0
               concat (format "%s%s%s %s: %s\n"
                              prefix
                              (if (= index last-index) "└── " "├── ")
                              (crate-tree-item-kind-word child)
                              (crate-tree-item-name child)
                              (crate-tree-item-vis-word child))
               concat (crate-tree--structure-children
                       child
                       (concat prefix
                               (if (= index last-index) "    " "│   ")))))))

(defun crate-tree--structure-text (root)
  "Return ROOT rendered in the `cargo-modules structure' format."
  (when root
    (concat (format "crate %s\n" (crate-tree-item-name root))
            (crate-tree--structure-children root ""))))

;;; Faces

(defface crate-tree-fold-marker
  '((t :inherit shadow))
  "Face for the fold marker of a row that holds children."
  :group 'crate)

(defface crate-tree-count
  '((t :inherit shadow))
  "Face for the count of a folded row."
  :group 'crate)

(defface crate-tree-kind
  '((t :inherit font-lock-keyword-face))
  "Face for the kind word of a tree row."
  :group 'crate)

(defface crate-tree-module-name
  '((t :inherit bold))
  "Face for the name of a module row."
  :group 'crate)

(defface crate-tree-visibility
  '((t :inherit font-lock-constant-face))
  "Face for the visibility word of a tree row."
  :group 'crate)

(defface crate-tree-location
  '((t :inherit line-number))
  "Face for the file and line of a tree row."
  :group 'crate)

(defface crate-tree-docs
  '((t :inherit shadow))
  "Face for the doc summary of a tree row."
  :group 'crate)

;;; Mode

(defconst crate-tree--all-kinds
  '(module struct union enum trait type-alias function constant static
    macro use struct-field variant assoc-const assoc-type proc-macro)
  "Every item kind that the parser emits.
The kind filter offers this list, and `crate-tree--default-kinds'
names the subset that a fresh table shows.")

(defun crate-tree--bookmark-make-record ()
  "Return a bookmark record for the current tree buffer.
The record holds the source, the fold set, the filters, the depth,
the sort and the row at point, so a jump lands on the same view."
  (let ((label (if crate-tree--directory
                   (format "Crate tree: %s (%s)"
                           crate-tree--name crate-tree--directory)
                 (format "Crate tree: %s" crate-tree--name))))
    `(,label
      (handler . crate-tree-bookmark-jump)
      (crate . ,crate-tree--name)
      (directory . ,crate-tree--directory)
      (folds . ,(hash-table-keys crate-tree--folded))
      (kinds . ,crate-tree--kinds)
      (public . ,crate-tree--public-only)
      (focus . ,crate-tree--focus)
      (depth . ,crate-tree--max-depth)
      (sort . ,(list-mode-sort-key))
      (reverse . ,crate-tree--reverse)
      (row . ,(list-mode-key-at-point)))))

(defvar-keymap crate-tree-filter-map
  :doc "Filter keymap for `crate-tree-mode'."
  "p" #'crate-tree-toggle-public
  "k" #'crate-tree-kind-filter
  "f" #'crate-tree-focus
  "r" #'crate-tree-reset-filters)

(defvar-keymap crate-tree-mode-map
  :doc "Keymap for `crate-tree-mode'."
  :parent list-mode-map
  "TAB" #'crate-tree-toggle
  "<double-mouse-1>" #'crate-tree-mouse-toggle
  "RET" #'crate-tree-visit
  "s" #'crate-tree-sort
  "S" #'crate-tree-reverse-sort
  "f" crate-tree-filter-map
  "y" #'crate-tree-copy-path
  "w" #'crate-tree-copy-dependency
  "C-c C-o" #'crate-tree-browse-url)

;; Depth keys: `1' shows the root alone, and `9' shows every depth.
(dotimes (number 10)
  (let ((depth number))
    (define-key crate-tree-mode-map (number-to-string depth)
      (lambda ()
        (interactive)
        (crate-tree-set-depth depth)))))

(define-derived-mode crate-tree-mode list-mode "Crate-Tree"
  "Major mode for the item structure of one Rust crate.

The table prints one row per item: name, kind, visibility, file and
line, and the first sentence of the doc comment.  The base
`list-mode' owns the walk, the sibling sort, the column fitting and
the expansion state, and `crate-tree--folded' decides which rows
start folded.

\\{crate-tree-mode-map}
\\<crate-tree-mode-map>
\\[crate-tree-toggle] folds or unfolds a row, `1' to `9' set the
depth, \\[crate-tree-sort] cycles the sibling order, and the `f'
prefix filters the table.  \\[crate-tree-visit] opens the source of
a row, read-only when that source is the vendored copy in the Nix
store, \\[crate-tree-browse-url] opens its docs.rs page, and
\\[crate-tree-copy-path] copies its item path."
  :interactive nil
  (setq-local crate-tree--folded (make-hash-table :test #'equal))
  (setq-local crate-tree--kinds crate-tree--default-kinds)
  (setq-local crate-tree--keep-cache (make-hash-table :test #'equal))
  (setq-local list-mode-columns
              (vector (list "Name" 24 #'crate-tree--sort-name-less-p)
                      (list "Kind" 8 #'crate-tree--sort-kind-less-p
                            :face 'crate-tree-kind)
                      (list "Vis" 3 #'crate-tree--sort-visibility-less-p
                            :face 'crate-tree-visibility)
                      (list "Location" 14 nil :face 'crate-tree-location)
                      (list "Docs" 0 nil :face 'crate-tree-docs)))
  (setq-local list-mode-refresh-function #'crate-tree--refresh)
  (setq-local bookmark-make-record-function
              #'crate-tree--bookmark-make-record)
  ;; The mode owns the fold state, and the base evil layer binds TAB to
  ;; `list-mode-toggle-row', which would leave `crate-tree--folded'
  ;; stale.  `evil-crate.el' binds the tree commands instead.
  (setq-local list-mode-evil-auto-enable nil)
  (when (bound-and-true-p list-mode-evil-mode)
    (list-mode-evil-mode -1))
  ;; The Location cell shows the file relative to the source root, so a
  ;; text property keeps the file that rustdoc wrote.  `thing-at-point'
  ;; reads that property through the provider.
  (setq-local thing-at-point-provider-alist
              (cons '(filename . crate-tree--thing-at-point-file)
                    thing-at-point-provider-alist))
  (list-mode-init)
  (hl-line-mode 1))

;;; Commands

;;;###autoload
(defun crate-tree (name)
  "Show the item structure of the database crate NAME."
  (interactive
   (list (list-collection-read-row (crate--collection) "Crate tree> ")))
  (let ((record (crate--crate name)))
    (unless record
      (user-error "No crate `%s'" name))
    (crate-tree--open (or (crate-record-name record) name) nil)))

;;;###autoload
(defun crate-tree-directory (directory)
  "Show the item structure of the crate in DIRECTORY."
  (interactive (list (crate-local--read-directory)))
  (let* ((directory (file-name-as-directory (expand-file-name directory)))
         (record (progn
                   (unless (file-exists-p (crate-local--manifest directory))
                     (user-error "No Cargo.toml in `%s'"
                                 (directory-file-name directory)))
                   (crate-local--record directory))))
    (unless record
      (user-error "Cannot read the crate metadata of `%s'"
                  (directory-file-name directory)))
    (crate-tree--open (crate-record-name record) directory)))

(defun crate-tree--open (name directory)
  "Show the tree of crate NAME, whose source sits in DIRECTORY.
A nil DIRECTORY names a database crate, which reads its document from
the Nix build.  A buffer that already holds the tree keeps its folds,
so a second call only displays it."
  (let ((buffer (if directory
                    (format "Crate Tree: %s (%s)"
                            name (directory-file-name directory))
                  (format "Crate Tree: %s" name))))
    (crate--display-buffer buffer)
    (unless (derived-mode-p 'crate-tree-mode)
      (crate-tree-mode)
      (setq-local crate-tree--name name)
      (setq-local crate-tree--directory
                  (and directory (directory-file-name directory)))
      (if directory
          (crate-tree--apply-json (crate-tree--json directory))
        (setq-local crate-doc--render-function
                    #'crate-tree--render-from-build)
        (crate-tree--apply-doc name)))
    (current-buffer)))

(defun crate-tree--render-from-build ()
  "Reprint the tree from a finished Nix rustdoc build."
  (crate-tree--apply-doc crate-tree--name))

(defun crate-tree-copy-dependency ()
  "Copy a Cargo.toml line for the crate of this table."
  (declare (modes crate-tree-mode))
  (interactive)
  (let* ((data (if crate-tree--directory
                   (crate-local--record crate-tree--directory)
                 (crate--crate crate-tree--name)))
         (line (crate--dependency-line
                (or (and data (crate-record-name data)) crate-tree--name)
                (and data (crate-record-latest-version data)))))
    (kill-new line)
    (message "Copied: %s" line)))

;;; Local rustdoc builds

;; `cargo doc' type-checks the crate, so the build costs about the same
;; as `cargo check'.  It needs the dependencies of the crate, so the
;; command runs outside Nix and resists the network: a local
;; development crate usually holds its dependencies in the cargo cache
;; already, so `--frozen' never needs a download.

(defcustom crate-tree-target-directory 'cache
  "Where a local rustdoc build writes its output.
`cache' names a directory below the user cache that a hash of the
manifest, the lockfile and the rustc version keys, so a build leaves
no `target' directory in the crate and survives an Emacs restart.
nil keeps the `target' directory that cargo picks.
A string names one target directory for every crate."
  :type '(choice (const :tag "Cache directory" cache)
                 (const :tag "Cargo default" nil)
                 (directory :tag "Directory"))
  :group 'crate)

(defcustom crate-tree-nix-enable t
  "When non-nil, build the rustdoc JSON of a local crate in the Nix sandbox.
The sandbox blocks the network and writes nothing outside its build
directory, and the Nix store caches a document whose source, lockfile
and rustc version do not change.  A sandbox build that fails falls
back to the local `cargo doc', so a crate with a private registry or a
system library still documents.  `tree-doc.nix' carries the build."
  :type 'boolean
  :group 'crate)

(defcustom crate-tree-nix-file nil
  "Path of the companion `tree-doc.nix' file.
nil means to look next to `crate.el' and in its `nix' directory.
The Nix package writes the store path of the file here, because the
installed package holds the Emacs Lisp files alone."
  :type '(choice (const :tag "Look next to crate.el" nil) file)
  :group 'crate)

(defvar crate-tree--json-cache (make-hash-table :test #'equal)
  "Parsed rustdoc JSON keyed by (tree MANIFEST).
A :failed sentinel caches a build that cannot run, so a reprint never
retries it.  `crate-tree--refresh' drops the entry before a rebuild.")

(defvar crate-tree--in-flight (make-hash-table :test #'equal)
  "Running rustdoc builds keyed by crate manifest.")

(defvar crate-tree--reason (make-hash-table :test #'equal)
  "Reason that a crate has no rustdoc JSON, keyed like the JSON cache.
A reader without a row must learn what to fix, so every failed start
and every failed build stores its reason here.")

(defvar-local crate-tree--status nil
  "Rustdoc build status of this table buffer.
nil means that no build ran, `running' a build that still runs, and
a string the reason that the crate has no rustdoc JSON.")

(defun crate-tree--json-cache-key (directory)
  "Return the cache key of the crate in DIRECTORY."
  (list 'tree (crate-local--manifest directory)))

(defun crate-tree--cache-root ()
  "Return the root of the rustdoc build cache.
A reader without `XDG_CACHE_HOME' or `HOME' gets a temporary
directory, so a build still names a place to write."
  (declare (side-effect-free t))
  (expand-file-name
   "crate.el/tree"
   (let ((xdg (getenv "XDG_CACHE_HOME"))
         (home (getenv "HOME")))
     (cond
      ((and xdg (not (string-empty-p xdg))) xdg)
      ((and home (not (string-empty-p home))) (expand-file-name ".cache" home))
      (t (expand-file-name "crate-el-cache" temporary-file-directory))))))

(defvar crate-tree--rustc-versions (make-hash-table :test #'equal)
  "Rustc version strings keyed by executable path.")

(defun crate-tree--rustc-version ()
  "Return the version of `crate-rustc-program', or nil."
  (when-let* ((program crate-rustc-program)
              (rustc (executable-find program)))
    (or (gethash rustc crate-tree--rustc-versions)
        (puthash rustc
                 (string-trim
                  (or (with-output-to-string
                        (ignore-errors
                          (call-process rustc nil standard-output nil
                                        "--version")))
                      ""))
                 crate-tree--rustc-versions))))

(defun crate-tree--lock-file (directory)
  "Return the lockfile path of the crate in DIRECTORY."
  (declare (pure t) (side-effect-free t))
  (expand-file-name "Cargo.lock"
                    (file-name-as-directory (expand-file-name directory))))

(defun crate-tree--file-contents (file)
  "Return the contents of FILE, or the empty string."
  (if (file-readable-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (buffer-string))
    ""))

(defun crate-tree--build-key (directory)
  "Return the directory name that keys the build of the crate in DIRECTORY.
The manifest, the lockfile and the rustc version take part, so a
changed dependency or a new compiler selects a fresh directory."
  (secure-hash
   'sha256
   (mapconcat #'identity
              (list (crate-local--manifest directory)
                    (crate-tree--file-contents
                     (crate-local--manifest directory))
                    (crate-tree--file-contents
                     (crate-tree--lock-file directory))
                    (or (crate-tree--rustc-version) ""))
              "\0")))

(defun crate-tree--target-directory (directory)
  "Return the target directory of the build of the crate in DIRECTORY.
nil means that the build keeps the `target' directory that cargo
picks.  See `crate-tree-target-directory'."
  (pcase crate-tree-target-directory
    ('cache (expand-file-name (crate-tree--build-key directory)
                              (crate-tree--cache-root)))
    ((pred null) nil)
    ((pred stringp) (expand-file-name crate-tree-target-directory))))

(defun crate-tree--doc-arguments (directory)
  "Return the `cargo doc' arguments of the crate in DIRECTORY.
A lockfile that exists gives `--frozen', which implies `--offline'
and `--locked', so the build reaches no network and rewrites no
lockfile.  A crate without a lockfile gets `--offline' alone,
because `--frozen' refuses to write one."
  (declare (side-effect-free t))
  (append (list "doc" "--lib" "--no-deps" "--document-private-items")
          (list (if (file-readable-p (crate-tree--lock-file directory))
                    "--frozen"
                  "--offline"))))

(defun crate-tree--nix-path ()
  "Return the path of the companion tree-doc.nix file, or nil."
  (crate-doc--companion-file crate-tree-nix-file
                             '("tree-doc.nix" "nix/tree-doc.nix")))

(defun crate-tree--workspace-root (metadata directory)
  "Return the workspace root that METADATA names, or DIRECTORY.
A sandbox build copies the workspace root, because a member resolves
its path dependencies against siblings."
  (let ((root (and metadata (gethash "workspace_root" metadata))))
    (if (and (stringp root) (file-directory-p root))
        (directory-file-name (crate-local--truename root))
      (directory-file-name (crate-local--truename directory)))))

(defun crate-tree--nix-root (key)
  "Return the store link path that holds the document of KEY.
The link keeps the document out of reach of the garbage collector, so
a second Emacs session reuses it."
  (expand-file-name (secure-hash 'sha256 (prin1-to-string key))
                    (expand-file-name "roots" (crate-tree--cache-root))))

(defun crate-tree--nix-store-path (out)
  "Return the store path in OUT that holds a documented crate.
`nix-build' prints that path, and `tree-doc.nix' installs the
document as `tree.json' there, so a readable file finds the line and
an unrelated line of the log names nothing."
  (with-current-buffer out
    (save-excursion
      (goto-char (point-max))
      (let (path)
        (while (and (not path) (not (bobp)))
          (forward-line -1)
          (let ((line (string-trim
                       (buffer-substring (point) (line-end-position)))))
            (when (and (string-prefix-p "/nix/store/" line)
                       (file-readable-p (expand-file-name "tree.json" line)))
              (setq path line))))
        path))))

(defun crate-tree--json-from-nix (out)
  "Return the parsed rustdoc JSON of the `nix-build' run that wrote OUT."
  (when-let* ((path (crate-tree--nix-store-path out)))
    (crate-tree--read-json (expand-file-name "tree.json" path))))

(defun crate-tree--lib-target (package)
  "Return the library target of the `cargo metadata' PACKAGE.
A package without a library target answers nil, and the tree mode
builds nothing for it."
  (when-let* ((targets (gethash "targets" package)))
    (seq-find (lambda (target)
                (seq-some (lambda (kind)
                            (member kind '("lib" "rlib" "dylib"
                                           "proc-macro")))
                          (crate-tree--ids (gethash "kind" target))))
              (append targets nil))))

(defun crate-tree--json-file (metadata manifest &optional target-directory)
  "Return the rustdoc JSON path that METADATA names for MANIFEST.
TARGET-DIRECTORY overrides the `target_directory' that METADATA
answers, so a build into the cache directory finds its own output."
  (when-let* ((package (crate-local--package metadata manifest))
              (target (crate-tree--lib-target package))
              (directory (or target-directory
                             (gethash "target_directory" metadata)))
              (name (gethash "name" target)))
    (expand-file-name (concat name ".json")
                      (expand-file-name "doc" directory))))

(defun crate-tree--read-json (file)
  "Return the parsed rustdoc JSON of FILE, or nil."
  (when (file-readable-p file)
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      (condition-case nil
          (json-parse-buffer)
        (error nil)))))

(defun crate-tree--build-environment (target-directory)
  "Return the environment list of a rustdoc build into TARGET-DIRECTORY.
Stable rustc writes JSON behind `-Z unstable-options', and
RUSTC_BOOTSTRAP lifts that gate.  A nil TARGET-DIRECTORY keeps the
`target' directory that cargo picks."
  (append (list "RUSTC_BOOTSTRAP=1"
                "RUSTDOCFLAGS=-Zunstable-options --output-format json"
                "CARGO_NET_OFFLINE=true")
          (when target-directory
            (list (concat "CARGO_TARGET_DIR=" target-directory)))
          (when-let* ((program crate-rustc-program)
                      (rustc (executable-find program)))
            (list (concat "RUSTC=" rustc)))))

(defun crate-tree--set-status (buffer status)
  "Set the rustdoc build status of BUFFER to STATUS."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq crate-tree--status status))))

(defun crate-tree--no-cargo-reason ()
  "Return the reason that no cargo command answers."
  (declare (side-effect-free t))
  (if crate-cargo-program
      (format "cargo `%s' is not on `executable-find'" crate-cargo-program)
    "`crate-cargo-program' is nil"))

(defun crate-tree--build-failed (buffer key reason)
  "Mark BUFFER, the tree of KEY, with the REASON of a failed start.
The JSON cache holds `:failed' for KEY, so a reprint never retries
the build, and BUFFER names the reason in place of the rows."
  (puthash key :failed crate-tree--json-cache)
  (puthash key reason crate-tree--reason)
  (crate-tree--set-status buffer reason)
  nil)

(defconst crate-tree--build-log-buffer "*crate-tree-build*"
  "Name of the buffer that keeps the output of a failed `cargo doc'.")

(defun crate-tree--clean-line (text)
  "Return TEXT without terminal escape sequences and outside space."
  (declare (pure t) (side-effect-free t))
  (string-trim (replace-regexp-in-string "\033\\[[0-9;]*[A-Za-z]" "" text)))

(defun crate-tree--failure-line (out)
  "Return the last line of OUT, the buffer of a `cargo doc' run."
  (with-current-buffer out
    (goto-char (point-max))
    (let (line)
      (while (and (not line) (not (bobp)))
        (forward-line -1)
        (let ((text (crate-tree--clean-line
                     (buffer-substring (point) (line-end-position)))))
          (when (not (string-empty-p text))
            (setq line text))))
      line)))

(defun crate-tree--error-line (out)
  "Return the first line of OUT that names a failure.
OUT holds the output of a `cargo doc' run.  A failed build writes its
cause above a trailing warning about the jobs that still run, so the
last line of OUT names no cause."
  (with-current-buffer out
    (save-excursion
      (goto-char (point-min))
      (let (line)
        (while (and (not line) (not (eobp)))
          (let ((text (crate-tree--clean-line
                       (buffer-substring (point) (line-end-position)))))
            (when (string-match-p "\\`\\(?:error\\|thread '.*' panicked\\)"
                                  text)
              (setq line text)))
          (forward-line 1))
        line))))

(defun crate-tree--failure-reason (out log)
  "Return the reason line of a build whose output sits in OUT.
LOG names the buffer that keeps OUT, so a reader reaches the lines
that OUT holds above the reported cause."
  (let ((cause (or (crate-tree--error-line out)
                   (crate-tree--failure-line out))))
    (if cause
        (format "`cargo doc' failed: %s (log in buffer `%s')" cause log)
      (format "`cargo doc' exited with an error (log in buffer `%s')" log))))

(defconst crate-tree--nix-log-buffer "*crate-tree-nix-build*"
  "Name of the buffer that keeps the output of a failed sandbox build.")

(defun crate-tree--record (buffer key json reason)
  "Print BUFFER, the tree of KEY, from JSON, and show REASON.
A nil JSON caches the `:failed' sentinel, so a reprint never retries,
and a nil REASON drops the stored one."
  (puthash key (or json :failed) crate-tree--json-cache)
  (if reason
      (puthash key reason crate-tree--reason)
    (remhash key crate-tree--reason))
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (derived-mode-p 'crate-tree-mode)
        (setq crate-tree--status reason)
        (crate-tree--apply-json (or json :failed))
        (when reason
          (message "crate-tree: %s" reason))))))

(defun crate-tree--finish-build (process out buffer key manifest json-file)
  "Record the result of the build that PROCESS ran.
OUT holds its output, BUFFER the tree, and KEY, MANIFEST and
JSON-FILE say where the cache entry, the build and the JSON live.
A failed build keeps OUT as `crate-tree--build-log-buffer' and names
its cause in BUFFER, in place of the rows."
  (let* ((exited (eq 0 (process-exit-status process)))
         (json (and exited (crate-tree--read-json json-file)))
         (log (and (null json) (buffer-live-p out)
                   (with-current-buffer out
                     (rename-buffer crate-tree--build-log-buffer t)
                     (buffer-name out))))
         (reason (unless json
                   (if exited
                       (format "`cargo doc' wrote no rustdoc JSON at %s"
                               (abbreviate-file-name json-file))
                     (crate-tree--failure-reason out log)))))
    (remhash manifest crate-tree--in-flight)
    (crate-tree--record buffer key json reason)
    (when (and (buffer-live-p out) (null log))
      (kill-buffer out))))

(defun crate-tree--start-cargo-build (directory buffer manifest program
                                                json-file)
  "Document the crate in DIRECTORY through `cargo doc', then reprint BUFFER.
MANIFEST names the crate, PROGRAM runs the build, and JSON-FILE says
where cargo writes the document."
  (let ((key (crate-tree--json-cache-key directory))
        (out (generate-new-buffer " *crate-tree-build*"))
        (doc (file-name-nondirectory
              (directory-file-name (file-name-directory manifest))))
        (arguments (crate-tree--doc-arguments directory))
        (environment (crate-tree--build-environment
                      (crate-tree--target-directory directory))))
    (condition-case nil
        (progn
          (let ((process-environment (append environment process-environment))
                ;; `make-process' runs the child in the
                ;; `default-directory' of the current buffer.
                (default-directory
                 (file-name-as-directory (expand-file-name directory))))
            (make-process
             :name (format "crate-tree-build-%s" doc)
             :buffer out
             :command (cons program arguments)
             :noquery t
             :sentinel
             (lambda (process _event)
               (when (memq (process-status process) '(exit signal))
                 (crate-tree--finish-build process out buffer key
                                           manifest json-file)))))
          (puthash manifest t crate-tree--in-flight)
          (crate-tree--set-status buffer 'running)
          t)
      (error
       (when (buffer-live-p out)
         (kill-buffer out))
       (crate-tree--build-failed buffer key "the build cannot start")))))

(defun crate-tree--finish-nix-build (process out buffer directory manifest
                                             program json-file)
  "Record the sandbox build that PROCESS ran, or retry through cargo.
OUT holds its output, BUFFER the tree of the crate in DIRECTORY, and
MANIFEST names that crate.  PROGRAM and JSON-FILE serve the retry.
Sandbox inputs that no
Nix expression names — a private registry, a system library, a
crate without a lockfile and with dependencies — fail there and
succeed through the local `cargo doc', so a failed sandbox build
keeps OUT as `crate-tree--nix-log-buffer' and retries."
  (let ((json (and (eq 0 (process-exit-status process))
                   (crate-tree--json-from-nix out))))
    (if json
        (progn
          (remhash manifest crate-tree--in-flight)
          (crate-tree--record buffer (crate-tree--json-cache-key directory)
                              json nil)
          (when (buffer-live-p out)
            (kill-buffer out)))
      (when (buffer-live-p out)
        (with-current-buffer out
          (rename-buffer crate-tree--nix-log-buffer t)))
      (crate-tree--start-cargo-build directory buffer manifest program
                                     json-file))))

(defun crate-tree--start-nix-build (directory buffer)
  "Document the crate in DIRECTORY in the Nix sandbox, then reprint BUFFER.
Return non-nil when a build runs, nil when Nix, the companion file or
the `cargo metadata' answer cannot name the inputs, so the caller
builds through `cargo doc' instead."
  (when-let* ((nix (executable-find "nix-build"))
              (nix-file (crate-tree--nix-path))
              (manifest (crate-local--manifest directory))
              (metadata (crate-local--metadata directory))
              (package (crate-local--package metadata manifest))
              (target (crate-tree--lib-target package))
              (lib (gethash "name" target))
              (root (crate-tree--workspace-root metadata directory))
              (relative (file-relative-name manifest root))
              ((not (string-prefix-p ".." relative))))
    (let* ((key (crate-tree--json-cache-key directory))
           (json-file (crate-tree--json-file
                       metadata manifest
                       (crate-tree--target-directory directory)))
           (program (and crate-cargo-program
                         (executable-find crate-cargo-program)))
           (link (crate-tree--nix-root key))
           (out (generate-new-buffer " *crate-tree-nix-build*")))
      (condition-case nil
          (progn
            (make-directory (file-name-directory link) t)
            (let ((default-directory
                   (file-name-as-directory (expand-file-name directory))))
              (make-process
               :name (format "crate-tree-nix-%s" lib)
               :buffer out
               :command (list nix nix-file
                              "--argstr" "crateDir" root
                              "--argstr" "manifestPath" relative
                              "--argstr" "libName" lib
                              "-o" link)
               :noquery t
               :sentinel
               (lambda (process _event)
                 (when (memq (process-status process) '(exit signal))
                   (crate-tree--finish-nix-build process out buffer directory
                                                 manifest program
                                                 json-file)))))
            (puthash manifest t crate-tree--in-flight)
            (crate-tree--set-status buffer 'running)
            t)
        (error
         (when (buffer-live-p out)
           (kill-buffer out))
         nil)))))

(defun crate-tree--start-local-build (directory buffer)
  "Document the crate in DIRECTORY, then reprint BUFFER.
Return non-nil when a build runs, nil when no cargo, no manifest or
no library target answers.  The sandbox build runs first when
`crate-tree-nix-enable' holds, and the local `cargo doc' answers a
failed sandbox build.  A failed start caches `:failed' and its
reason, so the table can name the fix."
  (let* ((manifest (crate-local--manifest directory))
         (key (crate-tree--json-cache-key directory))
         (program (and crate-cargo-program
                       (executable-find crate-cargo-program)))
         (metadata (and program (crate-local--metadata directory)))
         (target (and metadata (crate-tree--target-directory directory)))
         (json-file (and metadata
                         (crate-tree--json-file metadata manifest target))))
    (cond
     ((gethash manifest crate-tree--in-flight)
      (crate-tree--set-status buffer 'running)
      t)
     ((null program)
      (crate-tree--build-failed buffer key (crate-tree--no-cargo-reason)))
     ((null metadata)
      (crate-tree--build-failed
       buffer key "`cargo metadata' cannot read the manifest"))
     ((null json-file)
      (crate-tree--build-failed buffer key "the package has no library target"))
     ((and crate-tree-nix-enable
           (crate-tree--start-nix-build directory buffer))
      t)
     (t
      (crate-tree--start-cargo-build directory buffer manifest program
                                     json-file)))))

(defun crate-tree--json (directory)
  "Return the rustdoc JSON of the crate in DIRECTORY, or nil.
A cache miss starts an asynchronous `cargo doc' for the buffer that
asks, and that buffer reprints when the build ends."
  (when-let* ((manifest (crate-local--manifest directory))
              ((file-exists-p manifest)))
    (let* ((key (crate-tree--json-cache-key directory))
           (cached (gethash key crate-tree--json-cache)))
      (cond
       ((eq cached :failed)
        (setq crate-tree--status (gethash key crate-tree--reason))
        nil)
       (cached cached)
       (t
        (crate-tree--start-local-build directory (current-buffer))
        nil)))))

(defun crate-tree--forget-local (directory)
  "Drop the cached JSON and the cached reason of the crate in DIRECTORY."
  (let ((key (crate-tree--json-cache-key directory)))
    (remhash key crate-tree--json-cache)
    (remhash key crate-tree--reason)))

(defun crate-tree--apply-json (json)
  "Store JSON as the tree of the buffer and print it.
A `:failed' sentinel or nil leaves the old tree and its status in
place, so the table keeps naming why it holds no row."
  (when (and json (not (eq json :failed)))
    (setq crate-tree--root (crate-tree--items json)
          crate-tree--status nil)
    (crate-tree--set-source-root))
  (crate-tree--reprint))

(defun crate-tree--apply-doc (name)
  "Load the rustdoc JSON of the database crate NAME and print the table.
A nil answer leaves the build status in `crate-tree--status', so a
build that still runs or that cannot start shows in place of the
rows."
  (let ((json (crate-doc--json name)))
    (unless json
      (setq crate-tree--status (crate-doc--status-of name)))
    (crate-tree--apply-json json)))

(defun crate-tree--refresh (&rest _ignored)
  "Load the rustdoc JSON of the buffer source, then print it.
A local crate runs `cargo doc' again, and a database crate drops its
cached document first, so `g' retries a Nix build that could not
start."
  (declare (modes crate-tree-mode))
  (interactive)
  (if crate-tree--directory
      (progn
        (crate-tree--forget-local crate-tree--directory)
        (crate-tree--apply-json
         (crate-tree--json crate-tree--directory)))
    (crate-doc--forget crate-tree--name)
    (crate-tree--apply-doc crate-tree--name))
  (when (null crate-tree--root)
    (message "crate-tree: %s" (crate-tree--status-message))))

;;; Cells

(defun crate-tree--name-cell (item expanded)
  "Return the name cell of ITEM.
EXPANDED non-nil prints the open marker.  The marker and the count of
a folded row name their own face, so `crate-tree-module-name' paints
the name alone.  The cell carries the item path and the doc summary
as `help-echo', so a row that a narrow window cuts still names its
item."
  (let* ((children (length (crate-tree-item-children item)))
         (expandable (> children 0))
         (folded (and expandable (not expanded)))
         (cell (list-cell (cond ((not expandable) "  ")
                                (folded "▸ ")
                                (t "▾ "))
                          (and expandable 'crate-tree-fold-marker)
                          (or (crate-tree-item-name item) "") nil
                          (if folded (format " (%d)" children) "")
                          (and folded 'crate-tree-count))))
    (propertize cell
                'help-echo
                (concat (crate-tree-item-path item)
                        (if-let* ((docs (crate-tree-item-docs item)))
                            (concat "\n" docs)
                          "")))))

(defun crate-tree--span-label (file)
  "Return the Location label of FILE.
An absolute name of a database document answers relative to the
vendored crate root, and a name without a source root keeps its base
name, so ffap never resolves it against an unrelated directory."
  (declare (side-effect-free t))
  (if (not crate-tree--source-root)
      (file-name-nondirectory file)
    (if (not (file-name-absolute-p file))
        file
      (let ((relative (file-relative-name file crate-tree--source-root)))
        (if (string-prefix-p ".." relative)
            (file-name-nondirectory file)
          relative)))))

(defun crate-tree--location-cell (item)
  "Return the location cell of ITEM.
The cell shows the file relative to `crate-tree--source-root' and its
line, and its `crate-file' text property names the file that rustdoc
wrote, so `thing-at-point' and Embark reach the source."
  (declare (side-effect-free t))
  (if-let* ((span (crate-tree-item-span item)))
      (propertize (format "%s:%s"
                          (crate-tree--span-label (car span))
                          (cadr span))
                  'crate-file (car span))
    ""))

(defun crate-tree--thing-at-point-file ()
  "Return the source file of the Location cell at point, or nil.
Serves as a `thing-at-point-provider-alist' entry for
`crate-tree-mode'.  The `crate-file' text property holds the file that
rustdoc wrote, and `crate-tree--source-path' resolves it."
  (when-let* ((file (get-text-property (point) 'crate-file)))
    (crate-tree--source-path file)))

;;; Rendering

(defun crate-tree--goto-path (key)
  "Move point to the row of KEY, and answer non-nil on success.
KEY is the row key: a unique item key, or `:status' for the row
that names why the table holds no item."
  (when key
    (goto-char (point-min))
    (let ((found nil))
      (while (and (not found) (not (eobp)))
        (if (equal (car (last (get-text-property (point)
                                                'list-mode-key-path)))
                   key)
            (setq found t)
          (forward-line 1)))
      (when found
        (goto-char (line-beginning-position)))
      found)))

(defun crate-tree--status-message ()
  "Return the line that a table without rows shows."
  (declare (side-effect-free t))
  (cond
   ((eq crate-tree--status 'running)
    "Rustdoc build in progress…")
   ((stringp crate-tree--status)
    (concat "No rustdoc JSON: " crate-tree--status))
   (t "No rustdoc JSON yet.")))

(defun crate-tree--reprint (&optional keep-folds)
  "Print the table from the state of the current buffer.
KEEP-FOLDS leaves `crate-tree--folded' as the caller set it, for a
view that the caller restored.  Otherwise the fold set takes the state
of the rows that the base printed, so a fold command of `list-mode'
itself survives the rebuild.  An `equal' row list then prints nothing,
which is safe: every cell reads the parsed item, and the fold set was
just read back."
  (unless keep-folds
    (when list-mode-rows
      (crate-tree--reconcile-folds)))
  (setq-local crate-tree--keep-cache (make-hash-table :test #'equal))
  (list-mode-set-rows (list (crate-tree--top-row)))
  (when crate-tree--pending-row
    (when (crate-tree--goto-path crate-tree--pending-row)
      (setq crate-tree--pending-row nil))))

;;; Bookmarks

(defun crate-tree--bookmark-prop-set-p (record property)
  "Return non-nil when RECORD carries PROPERTY.
`bookmark-prop-get' answers nil for an absent key and for a saved
nil alike, so a key that holds a list needs this test."
  (assq property (cdr record)))

(defun crate-tree--bookmark-sort (record)
  "Return the sort of RECORD as a (NAME . DESCENDING) cons, or nil.
A record that an older version saved holds a sort symbol instead."
  (let ((sort (bookmark-prop-get record 'sort)))
    (cond
     ((consp sort) sort)
     ((eq sort 'name) (cons "Name" nil))
     ((eq sort 'kind) (cons "Kind" nil))
     ((eq sort 'visibility) (cons "Vis" nil)))))

(defun crate-tree--restore-bookmark (record)
  "Apply the view of RECORD to the current tree buffer.
The fold set of the record decides which rows show, and
`list-mode-init' drops the expansion memory of the table, so a row
that the record leaves folded stays folded.  A fold key that the
rebuilt tree no longer holds hides nothing."
  (when (crate-tree--bookmark-prop-set-p record 'folds)
    (setq-local crate-tree--folded (make-hash-table :test #'equal))
    (dolist (path (bookmark-prop-get record 'folds))
      (when (stringp path)
        (puthash path t crate-tree--folded))))
  (when (crate-tree--bookmark-prop-set-p record 'kinds)
    (setq-local crate-tree--kinds (bookmark-prop-get record 'kinds)))
  (setq-local crate-tree--public-only
              (and (bookmark-prop-get record 'public) t))
  (setq-local crate-tree--focus (bookmark-prop-get record 'focus))
  (when (crate-tree--bookmark-prop-set-p record 'depth)
    (setq-local crate-tree--max-depth (bookmark-prop-get record 'depth)))
  (let* ((raw (bookmark-prop-get record 'sort))
         (old (symbolp raw))
         (sort (crate-tree--bookmark-sort record))
         (reverse (bookmark-prop-get record 'reverse)))
    (setq-local crate-tree--reverse
                (and (or (null sort) (not old)) reverse t))
    (setq-local list-mode-default-sort-key
                (if (and old sort reverse)
                    (cons (car sort) t)
                  sort)))
  (setq-local crate-tree--pending-row (bookmark-prop-get record 'row))
  (list-mode-init)
  (crate-tree--reprint t))

(defun crate-tree-bookmark-jump (record)
  "Restore a crate tree bookmark RECORD.
A record that names a directory reopens that checkout, and a record
without one reopens the database crate."
  (interactive (list (read-from-minibuffer "Bookmark: ")))
  (let ((name (bookmark-prop-get record 'crate))
        (directory (bookmark-prop-get record 'directory)))
    (when (and directory
               (not (file-exists-p (crate-local--manifest directory))))
      (user-error "No crate in `%s'" directory))
    (crate-tree--open name directory)
    (crate-tree--restore-bookmark record)))
(put 'crate-tree-bookmark-jump 'bookmark-handler-type "Crate tree")

;;; Row commands

(defun crate-tree--item-at-point ()
  "Return the item of the row at point, or nil."
  (let ((row (list-mode-row-at-point)))
    (when (crate-tree-row-p row)
      (crate-tree-row-item row))))

(defun crate-tree--row-item ()
  "Return the item of the row at point, or signal a `user-error'."
  (or (crate-tree--item-at-point)
      (user-error "No item at point")))

(defun crate-tree--foldable-item ()
  "Return the item of the row at point, which must hold children."
  (let ((item (crate-tree--row-item)))
    (unless (crate-tree-item-children item)
      (user-error "%s has no children" (crate-tree-item-name item)))
    item))

(defun crate-tree-fold ()
  "Fold the row at point."
  (declare (modes crate-tree-mode))
  (interactive)
  (puthash (crate-tree--item-key (crate-tree--foldable-item)) t
           crate-tree--folded)
  (list-mode-collapse-row))

(defun crate-tree-unfold ()
  "Unfold the row at point.
The row could be folded while a filter or the depth limit hid its
children, so the command sets the row state and rebuilds the table
instead of asking the base to expand a row that it demoted."
  (declare (modes crate-tree-mode))
  (interactive)
  (remhash (crate-tree--item-key (crate-tree--foldable-item))
           crate-tree--folded)
  (crate-tree--reprint t))

(defun crate-tree-toggle ()
  "Fold or unfold the row at point.
A row that the base demoted shows no child, so it toggles the fold
set alone and the fold takes effect when the depth or the filter lets
its children show again."
  (declare (modes crate-tree-mode))
  (interactive)
  (let* ((item (crate-tree--foldable-item))
         (row (list-mode-row-at-point))
         (expanded (if (list-row-expandable row)
                       (list-row-expanded row)
                     (not (crate-tree--folded-p item)))))
    (if expanded
        (crate-tree-fold)
      (crate-tree-unfold))))

(defun crate-tree-mouse-toggle (event)
  "Fold or unfold the row that EVENT names."
  (declare (modes crate-tree-mode))
  (interactive "e")
  (mouse-set-point event)
  (crate-tree-toggle))

(defun crate-tree-set-depth (depth)
  "Show every row below DEPTH.
DEPTH 1 shows the crate row alone, and DEPTH 9 shows everything."
  (declare (modes crate-tree-mode))
  (interactive "nDepth: ")
  (setq-local crate-tree--max-depth
              (if (or (null depth) (>= depth 9)) nil (1- depth)))
  (crate-tree--reprint))

(defun crate-tree-sort ()
  "Sort the sibling lists by the next key."
  (declare (modes crate-tree-mode))
  (interactive)
  (let* ((key (list-mode-sort-key))
         (next (cond ((null key) "Name")
                     ((equal (car key) "Name") "Kind")
                     ((equal (car key) "Kind") "Vis")
                     (t nil))))
    (list-mode-set-sort next)
    (message "Sorted by %s"
             (or (car-safe (list-mode-sort-key)) "source"))))

(defun crate-tree-reverse-sort ()
  "Reverse the sibling order of the table.
A column sort flips its direction, and the source order reverses
its sibling lists."
  (declare (modes crate-tree-mode))
  (interactive)
  (let ((key (list-mode-sort-key)))
    (if key
        (progn
          (list-mode-set-sort (car key) (not (cdr key)))
          (message "Sibling order %s"
                   (if (cdr key) "forward" "reversed")))
      (setq-local crate-tree--reverse (not crate-tree--reverse))
      (crate-tree--reprint)
      (message "Sibling order %s"
               (if crate-tree--reverse "reversed" "forward")))))

(defun crate-tree-toggle-public ()
  "Show only public items, or every item."
  (declare (modes crate-tree-mode))
  (interactive)
  (setq-local crate-tree--public-only (not crate-tree--public-only))
  (crate-tree--reprint)
  (message "Public items %s"
           (if crate-tree--public-only "only" "and private items")))

(defun crate-tree-kind-filter (kinds)
  "Show only the item KINDS that the user names.
KINDS is a list of kind symbols.  An empty list shows the crate row
alone."
  (declare (modes crate-tree-mode))
  (interactive
   (list (mapcar #'intern
                 (completing-read-multiple
                  "Kinds (empty for none): "
                  (mapcar #'symbol-name crate-tree--all-kinds) nil t
                  (mapconcat #'symbol-name crate-tree--kinds ",")))))
  (setq-local crate-tree--kinds kinds)
  (crate-tree--reprint))

(defun crate-tree-focus (regexp)
  "Keep the subtree that REGEXP matches, or every row for an empty REGEXP."
  (declare (modes crate-tree-mode))
  (interactive (list (read-string "Focus on item path (empty for all): ")))
  (setq-local crate-tree--focus
              (let ((trimmed (string-trim regexp)))
                (unless (string-empty-p trimmed) trimmed)))
  (crate-tree--reprint))

(defun crate-tree-reset-filters ()
  "Drop every filter and sort of the table."
  (declare (modes crate-tree-mode))
  (interactive)
  (setq-local crate-tree--kinds crate-tree--default-kinds)
  (setq-local crate-tree--public-only nil)
  (setq-local crate-tree--focus nil)
  (setq-local crate-tree--max-depth nil)
  (setq-local crate-tree--reverse nil)
  (list-mode-set-sort nil)
  (crate-tree--reprint))

(defun crate-tree-copy-path ()
  "Copy the item path of the row at point."
  (declare (modes crate-tree-mode))
  (interactive)
  (let* ((item (crate-tree--item-at-point))
         (path (and item (crate-tree-item-path item))))
    (unless (stringp path)
      (user-error "No item at point"))
    (kill-new path)
    (message "Copied %s" path)))

(defun crate-tree--docs-url (path)
  "Return the docs.rs URL of item PATH."
  (when crate-tree--name
    (let ((item (string-remove-prefix (concat crate-tree--name "::") path)))
      (format "https://docs.rs/%s/latest/%s/%s"
              crate-tree--name crate-tree--name
              (string-replace "::" "/" item)))))

(defun crate-tree-browse-url ()
  "Open the docs.rs page of the row at point."
  (declare (modes crate-tree-mode))
  (interactive)
  (let* ((item (crate-tree--item-at-point))
         (path (and item (crate-tree-item-path item))))
    (unless (stringp path)
      (user-error "No item at point"))
    (browse-url (crate-tree--docs-url path))))

(defun crate-tree--source-bases (directory)
  "Return the base directories that a span may be relative to for DIRECTORY.
The crate directory comes first, then its ancestors that hold a
`Cargo.toml', so a member of a workspace answers both its own
spans and the spans that rustdoc writes against the root."
  (declare (side-effect-free t))
  (let* ((directory (file-name-as-directory (expand-file-name directory)))
         (bases (list directory))
         (parent (file-name-directory (directory-file-name directory))))
    (while (and parent
                (not (equal parent
                            (file-name-directory
                             (directory-file-name parent)))))
      (when (file-exists-p (expand-file-name "Cargo.toml" parent))
        (setq bases (append bases (list parent))))
      (setq parent (file-name-directory (directory-file-name parent))))
    bases))

(defun crate-tree--source-file (directory file)
  "Return the source file of DIRECTORY that FILE names.
Rustdoc writes a filename relative to the package, or to the
workspace root of one member, so the first base that holds the
file answers."
  (declare (side-effect-free t))
  (let ((bases (crate-tree--source-bases directory)))
    (or (seq-find #'file-exists-p
                  (mapcar (lambda (base) (expand-file-name file base))
                          bases))
        (expand-file-name file (car bases)))))

(defun crate-tree--first-span ()
  "Return the first (FILE LINE) span of the tree, or nil.
The rustdoc root item carries a span, so this names the file of the
crate root."
  (declare (side-effect-free t))
  (let ((stack (and crate-tree--root (list crate-tree--root)))
        span)
    (while (and stack (not span))
      (let ((item (pop stack)))
        (setq span (crate-tree-item-span item))
        (dolist (child (crate-tree-item-children item))
          (push child stack))))
    span))

(defun crate-tree--span-base (directory file)
  "Return the base of DIRECTORY that holds FILE, or nil."
  (declare (side-effect-free t))
  (seq-find (lambda (base) (file-exists-p (expand-file-name file base)))
            (crate-tree--source-bases directory)))

(defun crate-tree--store-root (file)
  "Return the crate root of the database span FILE, or nil.
A database document names an absolute path in the vendor directory
that the Nix store keeps, and the crate root holds its Cargo.toml."
  (declare (side-effect-free t))
  (and (file-name-absolute-p file)
       (file-exists-p file)
       (locate-dominating-file file "Cargo.toml")))

(defun crate-tree--set-source-root ()
  "Name the directory that the source names of the tree are relative to.
A local tree takes the base that holds the first span, so a member of
a workspace agrees with the root that rustdoc wrote against.  A
database tree takes the vendored crate root in the Nix store.  The
buffer then starts at that directory, so ffap and
`find-file-at-point' resolve the Location cell."
  (let ((span (crate-tree--first-span)))
    (setq-local crate-tree--source-root
                (cond
                 ((and span (file-name-absolute-p (car span)))
                  (or (crate-tree--store-root (car span))
                      (and crate-tree--directory
                           (car (crate-tree--source-bases
                                 crate-tree--directory)))))
                 ((and span crate-tree--directory)
                  (or (crate-tree--span-base crate-tree--directory (car span))
                      (car (crate-tree--source-bases
                            crate-tree--directory))))
                 (crate-tree--directory
                  (car (crate-tree--source-bases crate-tree--directory)))))
    (when crate-tree--source-root
      (setq-local default-directory
                  (file-name-as-directory crate-tree--source-root)))))

(defun crate-tree--source-path (file)
  "Return the source file that FILE names in this buffer, or nil.
A database span is absolute, and a local span is relative to
`crate-tree--source-root'.  A name that the root does not hold falls
back to the base search of `crate-tree--source-file'."
  (declare (side-effect-free t))
  (if (file-name-absolute-p file)
      (and (file-exists-p file) file)
    (let ((resolved (and crate-tree--source-root
                         (expand-file-name file crate-tree--source-root))))
      (or (and resolved (file-exists-p resolved) resolved)
          (when crate-tree--directory
            (let ((fallback (crate-tree--source-file
                             crate-tree--directory file)))
              (and (file-exists-p fallback) fallback)))))))

(defun crate-tree--visit-item (item)
  "Open the source of ITEM, an item of the crate in this buffer.
A source that the buffer cannot write, as the vendored file in the
Nix store, opens read-only."
  (let ((span (crate-tree-item-span item)))
    (unless span
      (user-error "%s carries no span" (crate-tree-item-name item)))
    (let ((file (crate-tree--source-path (car span))))
      (unless file
        (user-error "No source for %s" (crate-tree-item-name item)))
      (funcall (if (file-writable-p file)
                   #'find-file
                 #'find-file-read-only)
               file)
      (goto-char (point-min))
      (forward-line (1- (cadr span))))))

(defun crate-tree-visit ()
  "Open the source of the row at point.
A database row names the vendored source in the Nix store, so that
file opens read-only."
  (declare (modes crate-tree-mode))
  (interactive)
  (crate-tree--visit-item (crate-tree--row-item)))

;;; Evil

(defvar evil-after-load-hook)

(defun crate-tree--disable-list-evil ()
  "Turn the base evil layer off in every tree buffer.
`list-mode-evil-auto-setup' enables it in every list buffer when evil
loads, and it reads no buffer-local option, so a tree buffer that
outlived the load turns it off here."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (and (derived-mode-p 'crate-tree-mode)
                 (bound-and-true-p list-mode-evil-mode))
        (list-mode-evil-mode -1)))))

;; `list-mode' adds its own hook at the default depth, so depth 90 runs
;; this undo after the setup that it undoes.
(add-hook 'evil-after-load-hook #'crate-tree--disable-list-evil 90)

;;; Embark

;; Value-less defvar: silence the byte-compiler without binding the
;; variable, so the `defcustom' default of Embark survives when
;; crate-tree.el loads first.
(defvar embark-target-finders)

(defun crate-tree--embark-target-file-at-point ()
  "Target the source file of the Location cell at point.
Embark reads the `crate-file' text property, so the target keeps the
file that rustdoc wrote even when a narrow cell cuts the printed name.
The finder answers nil outside a row that carries the property."
  (when-let* ((file (crate-tree--thing-at-point-file))
              (bounds (crate--property-bounds 'crate-file)))
    (cons 'file (cons file bounds))))

(with-eval-after-load 'embark
  ;; `add-hook' prepends by default, so the finder runs before the
  ;; builtin ones, and it answers nil in every other buffer.
  (add-hook 'embark-target-finders #'crate-tree--embark-target-file-at-point))

(provide 'crate-tree)

;;; crate-tree.el ends here
