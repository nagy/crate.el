;;; crate-tree-test.el --- Tests for crate-tree -*- lexical-binding: t -*-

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

;; To run these tests:
;;
;;   emacs --batch -L . -L test -l test/crate-tree-test.el \
;;     -f ert-run-tests-batch-and-exit

;;; Code:

(require 'crate-tree)
(require 'ert)
(require 'cl-lib)
(require 'crate-test-helper)
(require 'ffap)

;;; Fixtures

(defconst crate-tree-test--json-path "@testHarnessJson@"
  "Path to the rustdoc JSON of the fixture crate.
The flake substitutes the store path of `nix/harness-doc.nix' into the copy
of `test/' that the check phase runs.")

(defvar crate-tree-test--fixture-directory
  (expand-file-name "fixtures/harness/"
                    (file-name-directory (or load-file-name
                                             buffer-file-name
                                             default-directory)))
  "Directory of the source of the fixture crate.")

(defvar crate-tree-test--json nil
  "Parsed fixture document, read once per session.")

(defun crate-tree-test--json ()
  "Return the parsed fixture document, or nil when it is absent."
  (when (and (not (string-prefix-p "@" crate-tree-test--json-path))
             (file-readable-p crate-tree-test--json-path))
    (or crate-tree-test--json
        (setq crate-tree-test--json
              (with-temp-buffer
                (insert-file-contents crate-tree-test--json-path)
                (goto-char (point-min))
                (json-parse-buffer))))))

(defvar crate-tree-test--tree nil
  "Parsed fixture tree, built once per session.")

(defun crate-tree-test--root ()
  "Return the fixture tree root, or nil when the document is absent."
  (when-let* ((json (crate-tree-test--json)))
    (or crate-tree-test--tree
        (setq crate-tree-test--tree (crate-tree--items json)))))

(defmacro crate-tree-test--with-root (&rest body)
  "Run BODY with `root' bound to the fixture tree.
Skip when no rustdoc JSON is present, which a plain shell run hits."
  (declare (indent 0) (debug t))
  `(let ((root (crate-tree-test--root)))
     (unless root
       (ert-skip "Fixture rustdoc JSON is absent"))
     ,@body))

(defun crate-tree-test--walk (item function)
  "Call the tree under ITEM through FUNCTION, ITEM included."
  (funcall function item)
  (mapc (lambda (child) (crate-tree-test--walk child function))
        (crate-tree-item-children item)))

(defun crate-tree-test--item (name)
  "Return the first item of the fixture tree named NAME."
  (let (found)
    (when-let* ((root (crate-tree-test--root)))
      (crate-tree-test--walk root
                             (lambda (item)
                               (when (and (not found)
                                          (equal (crate-tree-item-name item) name))
                                 (setq found item)))))
    found))

(defun crate-tree-test--item-at-path (path)
  "Return the fixture item whose display path is PATH."
  (let (found)
    (when-let* ((root (crate-tree-test--root)))
      (crate-tree-test--walk root
                             (lambda (item)
                               (when (and (not found)
                                          (equal (crate-tree-item-path item)
                                                 path))
                                 (setq found item)))))
    found))

(defun crate-tree-test--key (path)
  "Return the unique row key of the fixture item at PATH."
  (crate-tree-item-key (crate-tree-test--item-at-path path)))

(defun crate-tree-test--children-names (item)
  "Return the names of the children of ITEM, in order."
  (mapcar #'crate-tree-item-name (crate-tree-item-children item)))

(defun crate-tree-test--suite-directory ()
  "Return the directory that holds this suite."
  (file-name-directory
   (or load-file-name
       (locate-library "crate-tree-test")
       default-directory)))

(defun crate-tree-test--fixture-file (name)
  "Return the path of the fixture file NAME beside the suite."
  (expand-file-name name (crate-tree-test--suite-directory)))

;;; Items

(ert-deftest crate-tree-items-root ()
  "The parser answers the crate root of the fixture."
  (crate-tree-test--with-root
    (should (equal (crate-tree-item-name root) "harness"))
    (should (eq (crate-tree-item-kind root) 'module))
    (should (equal (crate-tree-item-kind-word root) "crate"))
    (should (equal (crate-tree-item-path root) "harness"))
    (should (equal (crate-tree-item-key root) "module:harness"))
    (should (equal (crate-tree-item-vis-word root) "pub"))))

(ert-deftest crate-tree-items-kind-words ()
  "Each item kind reads as the word that `cargo-modules' prints."
  (crate-tree-test--with-root
    (should (equal (crate-tree-item-kind-word (crate-tree-test--item "fetch"))
                   "async fn"))
    (should (equal (crate-tree-item-kind-word (crate-tree-test--item "fixed"))
                   "const fn"))
    (should (equal (crate-tree-item-kind-word (crate-tree-test--item "risky"))
                   "unsafe fn"))
    (should (equal (crate-tree-item-kind-word (crate-tree-test--item "Greet"))
                   "unsafe trait"))
    (should (equal (crate-tree-item-kind-word (crate-tree-test--item "Alias"))
                   "type"))
    (should (equal (crate-tree-item-kind-word (crate-tree-test--item "LIMIT"))
                   "const"))
    (should (equal (crate-tree-item-kind-word (crate-tree-test--item "NAME"))
                   "static"))
    (should (equal (crate-tree-item-kind-word (crate-tree-test--item "make_half"))
                   "macro"))
    (should (equal (crate-tree-item-kind-word (crate-tree-test--item "Red"))
                   "variant"))
    (should (equal (crate-tree-item-kind-word (crate-tree-test--item "left"))
                   "field"))))

(ert-deftest crate-tree-items-visibility ()
  "Rustdoc visibility maps onto the words that `cargo-modules' prints."
  (crate-tree-test--with-root
    (should (equal (crate-tree-item-vis-word (crate-tree-test--item "Half"))
                   "pub(crate)"))
    (should (equal (crate-tree-item-vis-word (crate-tree-test--item "secret"))
                   "pub(crate)"))
    (should (equal (crate-tree-item-vis-word (crate-tree-test--item "hello"))
                   "pub(crate)"))
    (should (equal (crate-tree-item-vis-word (crate-tree-test--item "root_public"))
                   "pub"))
    (should (equal (crate-tree-item-vis-word (crate-tree-test--item "root_private"))
                   "pub(crate)"))
    (should (equal (crate-tree-item-vis-word (crate-tree-test--item "handshake"))
                   "pub(self)"))
    (should (equal (crate-tree-item-vis-word (crate-tree-test--item "inner"))
                   "pub(self)"))
    (should (equal (crate-tree-item-vis-word (crate-tree-test--item "deep"))
                   "pub"))))

(ert-deftest crate-tree-items-impl-members ()
  "Inherent and written trait impls attach to their type in source order."
  (crate-tree-test--with-root
    (let ((half (crate-tree-test--item "Half")))
      (should (equal (crate-tree-test--children-names half)
                     '("left" "right" "new" "secret" "fetch" "fixed" "risky"
                       "generic" "hello"))))))

(ert-deftest crate-tree-items-drops-derived-impls ()
  "Synthetic and blanket impls add no row."
  (crate-tree-test--with-root
    (dolist (name '("borrow" "borrow_mut" "into" "from" "try_from"
                    "try_into" "type_id"))
      (should-not (crate-tree-test--item name)))))

(ert-deftest crate-tree-items-drops-derive-generated-methods ()
  "An impl that a derive macro wrote never reaches the tree.
Rustdoc tags a derived impl with `automatically_derived', and the
fixture crate derives nothing, so this document stands in."
  (let* ((json (json-parse-string
                (concat
                 "{\"format_version\":57,\"root\":0,\"index\":{"
                 "\"0\":{\"id\":0,\"name\":\"dtest\","
                 "\"visibility\":\"public\","
                 "\"inner\":{\"module\":{\"items\":[1]}}},"
                 "\"1\":{\"id\":1,\"name\":\"Foo\","
                 "\"visibility\":\"public\","
                 "\"inner\":{\"struct\":{\"kind\":{\"plain\":"
                 "{\"fields\":[]}},\"impls\":[10,20]}}},"
                 "\"10\":{\"id\":10,\"name\":null,"
                 "\"visibility\":\"default\",\"attrs\":[],"
                 "\"inner\":{\"impl\":{\"trait\":null,\"items\":[11],"
                 "\"is_synthetic\":false,\"blanket_impl\":null}}},"
                 "\"11\":{\"id\":11,\"name\":\"own\","
                 "\"visibility\":\"public\","
                 "\"inner\":{\"function\":{\"header\":{}}}},"
                 "\"20\":{\"id\":20,\"name\":null,"
                 "\"visibility\":\"default\","
                 "\"attrs\":[\"automatically_derived\"],"
                 "\"inner\":{\"impl\":{\"trait\":{\"path\":\"Hash\"},"
                 "\"items\":[21],\"is_synthetic\":false,"
                 "\"blanket_impl\":null}}},"
                 "\"21\":{\"id\":21,\"name\":\"hash\","
                 "\"visibility\":\"default\","
                 "\"inner\":{\"function\":{\"header\":{}}}}}}")
                :object-type 'hash-table))
         (root (crate-tree--items json))
         (foo (car (crate-tree-item-children root))))
    (should (equal (crate-tree-item-name foo) "Foo"))
    (should (equal (mapcar #'crate-tree-item-name
                           (crate-tree-item-children foo))
                   '("own")))
    (should-not (string-match-p "hash" (crate-tree--structure-text root)))))

(ert-deftest crate-tree-items-spans ()
  "An item carries its file and line, and an impl carries none."
  (crate-tree-test--with-root
    (let ((span (crate-tree-item-span (crate-tree-test--item "fetch"))))
      (should (equal (car span) "src/lib.rs"))
      (should (integerp (cadr span))))
    (let ((span (crate-tree-item-span (crate-tree-test--item "connect"))))
      (should (equal (car span) "src/api/net.rs")))
    (should (equal (car (crate-tree-item-span
                         (crate-tree-test--item "Request")))
                   "src/api.rs"))))

(ert-deftest crate-tree-items-docs ()
  "The parser keeps the first sentence of the doc comment."
  (crate-tree-test--with-root
    (should (equal (crate-tree-item-docs root)
                   "Harness crate for the crate.el tree tests."))
    (should (equal (crate-tree-item-docs (crate-tree-test--item "net"))
                   "Networking."))
    (should (equal (crate-tree-item-docs (crate-tree-test--item "Red"))
                   "The red variant."))
    (should-not (crate-tree-item-docs (crate-tree-test--item "Half")))))

(ert-deftest crate-tree-items-attributes ()
  "Attributes and deprecation stay on the item that carries them."
  (crate-tree-test--with-root
    (should (member "macro_export"
                    (crate-tree-item-attrs (crate-tree-test--item "make_half"))))
    (should (equal (crate-tree-item-deprecation (crate-tree-test--item "Color"))
                   "use Color instead"))
    (should-not (crate-tree-item-deprecation (crate-tree-test--item "Half")))))

(ert-deftest crate-tree-items-source-order ()
  "Module children keep declaration order, not name order."
  (crate-tree-test--with-root
    (should (equal (crate-tree-test--children-names root)
                   '("api" "hidden" "money" "Request" "root_public"
                     "root_private" "Half" "LIMIT" "NAME" "Alias" "Greet"
                     "Color" "make_half")))))

(ert-deftest crate-tree-items-unknown-format ()
  "An unknown rustdoc format version refuses to parse."
  (let ((json (make-hash-table :test #'equal)))
    (puthash "format_version" 1 json)
    (should-error (crate-tree--items json) :type 'user-error)))

(ert-deftest crate-tree-items-no-document ()
  "A value that holds no rustdoc document answers nil."
  (should-not (crate-tree--items nil))
  (should-not (crate-tree--items (make-hash-table :test #'equal))))

(ert-deftest crate-tree-items-keys-are-unique ()
  "The fixture tree gives every item one unique row key."
  (crate-tree-test--with-root
    (let ((seen (make-hash-table :test #'equal))
          duplicates)
      (crate-tree-test--walk root
                             (lambda (item)
                               (let ((key (crate-tree-item-key item)))
                                 (when (gethash key seen)
                                   (push key duplicates))
                                 (puthash key t seen))))
      (should-not duplicates)
      (should (equal (crate-tree-item-key (crate-tree-test--item "fetch"))
                     "module:harness/struct:Half/function:fetch"))
      (should (equal (crate-tree-item-key (crate-tree-test--item "hello"))
                     (concat "module:harness/struct:Half/impl "
                             "harness::Greet for harness::Half/function:hello"))))))

(ert-deftest crate-tree-items-trait-impl-keys-differ ()
  "Trait impl members with one name get distinct keys."
  (let* ((json (json-parse-string
                (concat
                 "{\"format_version\":57,\"root\":0,"
                 "\"paths\":{"
                 "\"1\":{\"path\":[\"dtest\",\"Thing\"],\"kind\":\"struct\"},"
                 "\"100\":{\"path\":[\"core\",\"cmp\",\"PartialEq\"],"
                 "\"kind\":\"trait\"},"
                 "\"101\":{\"path\":[\"std\",\"string\",\"String\"],"
                 "\"kind\":\"struct\"}},"
                 "\"index\":{"
                 "\"0\":{\"id\":0,\"name\":\"dtest\","
                 "\"visibility\":\"public\",\"inner\":{\"module\":"
                 "{\"items\":[1]}}},"
                 "\"1\":{\"id\":1,\"name\":\"Thing\","
                 "\"visibility\":\"public\",\"inner\":{\"struct\":"
                 "{\"kind\":{\"plain\":{\"fields\":[]}},"
                 "\"impls\":[10,20,30,40]}}},"
                 "\"10\":{\"id\":10,\"visibility\":\"default\","
                 "\"inner\":{\"impl\":{\"trait\":{\"path\":\"PartialEq\","
                 "\"id\":100,\"args\":{\"angle_bracketed\":{\"args\":"
                 "[{\"type\":{\"primitive\":\"str\"}}],\"constraints\":[]}}},"
                 "\"for\":{\"resolved_path\":{\"path\":\"Thing\","
                 "\"id\":1,\"args\":null}},\"items\":[11],"
                 "\"is_synthetic\":false,\"blanket_impl\":null}}},"
                 "\"11\":{\"id\":11,\"name\":\"eq\","
                 "\"visibility\":\"default\","
                 "\"inner\":{\"function\":{\"header\":{}}}},"
                 "\"20\":{\"id\":20,\"visibility\":\"default\","
                 "\"inner\":{\"impl\":{\"trait\":{\"path\":\"PartialEq\","
                 "\"id\":100,\"args\":{\"angle_bracketed\":{\"args\":"
                 "[{\"type\":{\"resolved_path\":{\"path\":\"String\","
                 "\"id\":101,\"args\":null}}}],\"constraints\":[]}}},"
                 "\"for\":{\"resolved_path\":{\"path\":\"Thing\","
                 "\"id\":1,\"args\":null}},\"items\":[21],"
                 "\"is_synthetic\":false,\"blanket_impl\":null}}},"
                 "\"21\":{\"id\":21,\"name\":\"eq\","
                 "\"visibility\":\"default\","
                 "\"inner\":{\"function\":{\"header\":{}}}},"
                 "\"30\":{\"id\":30,\"visibility\":\"default\","
                 "\"inner\":{\"impl\":{\"trait\":{\"path\":\"PartialEq\","
                 "\"id\":100,\"args\":{\"angle_bracketed\":{\"args\":"
                 "[{\"type\":{\"resolved_path\":{\"path\":\"Thing\","
                 "\"id\":1,\"args\":null}}}],\"constraints\":[]}}},"
                 "\"for\":{\"borrowed_ref\":{\"lifetime\":null,"
                 "\"is_mutable\":false,\"type\":{\"primitive\":\"str\"}}},"
                 "\"items\":[31],\"is_synthetic\":false,"
                 "\"blanket_impl\":null}}},"
                 "\"31\":{\"id\":31,\"name\":\"eq\","
                 "\"visibility\":\"default\","
                 "\"inner\":{\"function\":{\"header\":{}}}},"
                 "\"40\":{\"id\":40,\"visibility\":\"default\","
                 "\"inner\":{\"impl\":{\"trait\":null,"
                 "\"for\":{\"resolved_path\":{\"path\":\"Thing\","
                 "\"id\":1,\"args\":null}},\"items\":[41],"
                 "\"is_synthetic\":false,\"blanket_impl\":null}}},"
                 "\"41\":{\"id\":41,\"name\":\"eq\","
                 "\"visibility\":\"default\","
                 "\"inner\":{\"function\":{\"header\":{}}}}}}")
                :object-type 'hash-table))
         (root (crate-tree--items json))
         (thing (car (crate-tree-item-children root)))
         (children (crate-tree-item-children thing)))
    (should (equal (mapcar #'crate-tree-item-path children)
                   '("dtest::Thing::eq" "dtest::Thing::eq"
                     "dtest::Thing::eq" "dtest::Thing::eq")))
    (should (equal (mapcar #'crate-tree-item-key children)
                   '("module:dtest/struct:Thing/impl core::cmp::PartialEq<str> for dtest::Thing/function:eq"
                     "module:dtest/struct:Thing/impl core::cmp::PartialEq<std::string::String> for dtest::Thing/function:eq"
                     "module:dtest/struct:Thing/impl core::cmp::PartialEq<dtest::Thing> for &str/function:eq"
                     "module:dtest/struct:Thing/function:eq")))))

(ert-deftest crate-tree-items-kind-key-separates-names ()
  "A module and a function, and a field and a method, keep distinct keys."
  (let* ((json (json-parse-string
                (concat
                 "{\"format_version\":57,\"root\":0,\"index\":{"
                 "\"0\":{\"id\":0,\"name\":\"dtest\","
                 "\"visibility\":\"public\",\"inner\":{\"module\":"
                 "{\"items\":[1,2,3]}}},"
                 "\"1\":{\"id\":1,\"name\":\"foo\",\"visibility\":\"public\","
                 "\"inner\":{\"module\":{\"items\":[]}}},"
                 "\"2\":{\"id\":2,\"name\":\"foo\",\"visibility\":\"public\","
                 "\"inner\":{\"function\":{\"header\":{}}}},"
                 "\"3\":{\"id\":3,\"name\":\"Pair\",\"visibility\":\"public\","
                 "\"inner\":{\"struct\":{\"kind\":{\"plain\":"
                 "{\"fields\":[4]}},\"impls\":[5]}}},"
                 "\"4\":{\"id\":4,\"name\":\"x\",\"visibility\":\"public\","
                 "\"inner\":{\"struct_field\":null}},"
                 "\"5\":{\"id\":5,\"visibility\":\"default\","
                 "\"inner\":{\"impl\":{\"trait\":null,\"items\":[6],"
                 "\"is_synthetic\":false,\"blanket_impl\":null}}},"
                 "\"6\":{\"id\":6,\"name\":\"x\",\"visibility\":\"public\","
                 "\"inner\":{\"function\":{\"header\":{}}}}}}")
                :object-type 'hash-table))
         (root (crate-tree--items json))
         (children (crate-tree-item-children root))
         (pair (seq-find (lambda (item)
                           (equal (crate-tree-item-name item) "Pair"))
                         children)))
    (should (equal (mapcar #'crate-tree-item-key (seq-take children 2))
                   '("module:dtest/module:foo"
                     "module:dtest/function:foo")))
    (should (equal (mapcar #'crate-tree-item-key
                           (crate-tree-item-children pair))
                   '("module:dtest/struct:Pair/struct-field:x"
                     "module:dtest/struct:Pair/function:x")))))

(ert-deftest crate-tree-items-duplicate-key-falls-back-to-span ()
  "A remaining duplicate key takes the item span, then its rustdoc id."
  (let* ((json (json-parse-string
                (concat
                 "{\"format_version\":57,\"root\":0,\"index\":{"
                 "\"0\":{\"id\":0,\"name\":\"dtest\","
                 "\"visibility\":\"public\",\"inner\":{\"module\":"
                 "{\"items\":[1,2]}}},"
                 "\"1\":{\"id\":1,\"name\":null,\"visibility\":\"default\","
                 "\"span\":{\"filename\":\"src/lib.rs\",\"begin\":[1,1],"
                 "\"end\":[1,10]},\"inner\":{\"use\":{\"source\":\"a::*\","
                 "\"name\":\"*\",\"id\":10,\"is_glob\":true}}},"
                 "\"2\":{\"id\":2,\"name\":null,\"visibility\":\"default\","
                 "\"span\":{\"filename\":\"src/lib.rs\",\"begin\":[2,1],"
                 "\"end\":[2,10]},\"inner\":{\"use\":{\"source\":\"b::*\","
                 "\"name\":\"*\",\"id\":11,\"is_glob\":true}}}}}")
                :object-type 'hash-table))
         (root (crate-tree--items json)))
    (should (equal (mapcar #'crate-tree-item-key
                           (crate-tree-item-children root))
                   '("module:dtest/use:*"
                     "module:dtest/use:*@src/lib.rs:2")))))

;;; Rows

(defun crate-tree-test--folded (&rest paths)
  "Return a fold state that holds PATHS."
  (cons 'crate-tree-test-paths paths))

(defun crate-tree-test--apply-state (state)
  "Apply the view STATE, a plist, to the current tree buffer."
  (let ((folded (plist-get state :folded)))
    (setq-local crate-tree--folded
                (cond
                 ((null folded) (make-hash-table :test #'equal))
                 ((and (consp folded)
                       (eq (car folded) 'crate-tree-test-paths))
                  (let ((table (make-hash-table :test #'equal)))
                    (dolist (path (cdr folded))
                      (puthash (crate-tree-test--key path) t table))
                    table))
                 (t folded))))
  (setq-local crate-tree--kinds
              (if (plist-member state :kinds)
                  (plist-get state :kinds)
                crate-tree--default-kinds))
  (setq-local crate-tree--public-only (plist-get state :public-only))
  (setq-local crate-tree--focus (plist-get state :focus))
  (setq-local crate-tree--max-depth (plist-get state :max-depth))
  (setq-local crate-tree--reverse (plist-get state :reverse))
  (when-let* ((sort (plist-get state :sort)))
    (list-mode-set-sort
     (pcase sort
       ('name "Name")
       ('kind "Kind")
       ('visibility "Vis"))
     (plist-get state :reverse))))

(defmacro crate-tree-test--with-crate-source (&rest body)
  "Run BODY with `root' and `file' naming a temporary crate source.
ROOT holds a Cargo.toml, and FILE is its src/lib.rs."
  (declare (indent 0) (debug t))
  `(let* ((root (file-name-as-directory (make-temp-file "crate-tree-" t)))
          (file (expand-file-name "src/lib.rs" root)))
     (unwind-protect
         (progn
           (make-directory (file-name-directory file) t)
           (with-temp-file (expand-file-name "Cargo.toml" root) (insert ""))
           (with-temp-file file (insert "pub fn f() {}\n"))
           ,@body)
       (delete-directory root t))))

(defmacro crate-tree-test--with-table (state &rest body)
  "Apply STATE to a `crate-tree-mode' buffer of the fixture tree, then BODY.
STATE is a plist that `crate-tree-test--apply-state' reads."
  (declare (indent 1) (debug t))
  `(let ((root (crate-tree-test--root)))
     (unless root
       (ert-skip "Fixture rustdoc JSON is absent"))
     (with-temp-buffer
       (crate-tree-mode)
       (setq-local crate-tree--root root)
       (setq-local crate-tree--name "harness")
       (setq-local crate-tree--source-root crate-tree-test--fixture-directory)
       (crate-tree-test--apply-state ,state)
       (crate-tree--reprint)
       ,@body)))

(defun crate-tree-test--visible ()
  "Return the printed rows of the current table, as (ROW . DEPTH) conses."
  (list-mode-visible-rows))

(defun crate-tree-test--item-of (row)
  "Return the item that ROW prints."
  (crate-tree-row-item row))

(defun crate-tree-test--row-match-p (row path)
  "Return non-nil when ROW has item path or unique key PATH."
  (or (equal (list-row-key row) path)
      (and (crate-tree-row-p row)
           (equal (crate-tree-item-path (crate-tree-row-item row)) path))))

(defun crate-tree-test--row-of (path)
  "Return the printed row whose item path or key is PATH."
  (car (seq-find (lambda (pair)
                   (crate-tree-test--row-match-p (car pair) path))
                 (crate-tree-test--visible))))

(defun crate-tree-test--row-names (&optional state)
  "Return the names of the rows that STATE shows."
  (crate-tree-test--with-table state
    (mapcar (lambda (pair) (crate-tree-item-name
                            (crate-tree-test--item-of (car pair))))
            (crate-tree-test--visible))))

(ert-deftest crate-tree-rows-keys-are-unique ()
  "The printed fixture table has no repeated row key."
  (crate-tree-test--with-table nil
    (let ((keys (crate-tree-test--row-keys)))
      (should (equal keys (delete-dups (copy-sequence keys)))))))

(ert-deftest crate-tree-rows-default-order ()
  "The default state shows every kind of the cargo-modules set, in source order."
  (crate-tree-test--with-table nil
    (let ((rows (crate-tree-test--visible)))
      (should (equal (mapcar (lambda (pair)
                               (crate-tree-item-name
                                (crate-tree-test--item-of (car pair))))
                             (seq-take rows 5))
                     '("harness" "api" "net" "connect" "handshake")))
      (should (equal (mapcar #'cdr (seq-take rows 3)) '(0 1 2)))
      (should (equal (crate-tree-item-name
                      (crate-tree-test--item-of
                       (caar (last rows))))
                     "name")))))

(ert-deftest crate-tree-rows-default-kinds-drop-extra-kinds ()
  "Fields, variants, consts, statics, macros and uses stay hidden by default."
  (let ((names (crate-tree-test--row-names nil)))
    (dolist (name '("left" "Red" "LIMIT" "NAME" "make_half"))
      (should-not (member name names)))))

(ert-deftest crate-tree-rows-kind-filter ()
  "The kind list gates a whole subtree, and the root never drops."
  (let ((names (crate-tree-test--row-names '(:kinds (module)))))
    (should (equal names '("harness" "api" "net" "parse" "hidden"
                           "inner" "money" "currency"))))
  (should (equal (crate-tree-test--row-names '(:kinds ())) '("harness"))))

(ert-deftest crate-tree-rows-extra-kinds ()
  "A kind list that names a field shows the field and its parent."
  (let ((names (crate-tree-test--row-names
                '(:kinds (module struct struct-field function)))))
    (should (member "left" names))
    (should (member "right" names))
    (should (member "Half" names))
    (should-not (member "Red" names))))

(ert-deftest crate-tree-rows-fold ()
  "A folded item keeps its row and hides every descendant."
  (let ((names (crate-tree-test--row-names
                (list :folded (crate-tree-test--folded "harness::api")))))
    (should (member "api" names))
    (should-not (member "net" names))
    (should-not (member "connect" names))
    (should (member "hidden" names))))

(ert-deftest crate-tree-rows-fold-keeps-depth ()
  "A fold leaves the depth of the rows around it alone."
  (crate-tree-test--with-table
      (list :folded (crate-tree-test--folded "harness::api"))
    (let ((hidden (seq-find (lambda (pair)
                              (equal (crate-tree-item-name
                                      (crate-tree-test--item-of (car pair)))
                                     "hidden"))
                            (crate-tree-test--visible))))
      (should (equal (cdr hidden) 1)))))

(ert-deftest crate-tree-rows-public-only ()
  "The public filter keeps the private ancestor of a public item."
  (let ((names (crate-tree-test--row-names '(:public-only t))))
    (should (member "connect" names))
    (should-not (member "handshake" names))
    (should-not (member "root_private" names))
    ;; `hidden' is private, but it holds a public item, so it stays as
    ;; the context of that item.
    (should (member "hidden" names))
    (should (member "hidden_public" names))))

(ert-deftest crate-tree-rows-max-depth ()
  "The depth limit cuts every row below it."
  (crate-tree-test--with-table '(:max-depth 1)
    (let ((rows (crate-tree-test--visible)))
      (should (seq-every-p (lambda (pair) (<= (cdr pair) 1)) rows))
      (should (= (length rows) 10)))))

(ert-deftest crate-tree-rows-focus ()
  "The focus keeps the matching subtree and the ancestors of the match."
  (should (equal (crate-tree-test--row-names '(:focus "net"))
                 '("harness" "api" "net" "connect" "handshake"
                   "Socket" "open"))))

(ert-deftest crate-tree-rows-sort-name ()
  "A name sort orders every sibling list, parents first."
  (let ((names (crate-tree-test--row-names '(:sort name))))
    (should (equal (seq-take names 3) '("harness" "Alias" "Color")))
    (should (equal (seq-drop names (- (length names) 2))
                   '("root_private" "root_public")))))

(ert-deftest crate-tree-rows-sort-reverse ()
  "A reversed sort reverses the whole list."
  (let ((names (crate-tree-test--row-names '(:sort name :reverse t))))
    (should (equal (seq-take names 3) '("harness" "root_public"
                                        "root_private")))))

(ert-deftest crate-tree-rows-name-cell-marker ()
  "A name cell marks a foldable row and counts the children of a folded one."
  (let ((cell-of (lambda (path)
                   (aref (list-row-cells (crate-tree-test--row-of path) nil) 0))))
    (crate-tree-test--with-table nil
      (let ((cell (funcall cell-of "harness::api")))
        (should (equal "▾ api" (substring-no-properties cell)))
        (should (eq 'crate-tree-fold-marker (get-text-property 0 'face cell)))
        (should-not (get-text-property 2 'face cell))))
    (crate-tree-test--with-table
        (list :folded (crate-tree-test--folded "harness::api"))
      (let ((cell (funcall cell-of "harness::api")))
        (should (equal "▸ api (3)" (substring-no-properties cell)))
        (should (eq 'crate-tree-count (get-text-property 5 'face cell)))))
    (crate-tree-test--with-table nil
      (should (equal "  connect"
                     (substring-no-properties
                      (funcall cell-of "harness::api::net::connect")))))))

;;; Mode

(defmacro crate-tree-test--with-buffer (&rest body)
  "Run BODY in a `crate-tree-mode' buffer of the fixture crate."
  (declare (indent 0) (debug t))
  `(crate-tree-test--with-table nil ,@body))

(defmacro crate-tree-test--with-displayed (&rest body)
  "Run BODY with `displayed' bound to the buffer that the tree opens.
The buffer is killed afterwards."
  (declare (indent 0) (debug t))
  `(let ((displayed nil))
     (unwind-protect
         (cl-letf (((symbol-function 'crate--display-buffer)
                    (lambda (buffer)
                      (setq displayed (get-buffer-create buffer))
                      (set-buffer displayed))))
           ,@body)
       (when (buffer-live-p displayed)
         (kill-buffer displayed)))))

(defun crate-tree-test--row-ids ()
  "Return the item paths of the printed rows, in print order."
  (mapcar (lambda (pair)
            (let ((row (car pair)))
              (if (crate-tree-row-p row)
                  (crate-tree-item-path (crate-tree-row-item row))
                (list-row-key row))))
          (crate-tree-test--visible)))

(defun crate-tree-test--row-keys ()
  "Return the row keys of the printed rows, in print order."
  (mapcar (lambda (pair) (list-row-key (car pair)))
          (crate-tree-test--visible)))

(defun crate-tree-test--goto (path)
  "Move point to the row of PATH.
PATH may be a display path or a unique row key."
  (let ((line 1)
        (found nil))
    (dolist (pair (crate-tree-test--visible))
      (when (and (not found)
                 (crate-tree-test--row-match-p (car pair) path))
        (setq found t))
      (unless found
        (setq line (1+ line))))
    (unless found
      (error "No row for %s" path))
    (goto-char (point-min))
    (forward-line (1- line))))

(ert-deftest crate-tree-mode-header ()
  "The header line holds the column titles, without a summary."
  (crate-tree-test--with-buffer
    (should (equal (mapcar #'car (append tabulated-list-format nil))
                   '("Name" "Kind" "Vis" "Location" "Docs")))
    (should header-line-format)
    ;; The line carries no row count, filter or sort note of its own.
    (should-not (string-match-p
                 "rows\\|public only\\|focus:"
                 (mapconcat (lambda (part) (if (stringp part) part ""))
                            header-line-format "")))))

(ert-deftest crate-tree-mode-columns ()
  "A printed row carries the five cells."
  (crate-tree-test--with-buffer
    (goto-char (point-min))
    (forward-line 1)
    (should (looking-at-p "[[:space:]]*▾ api[[:space:]]+mod"))
    (let ((line (buffer-substring-no-properties
                 (line-beginning-position) (line-end-position))))
      (should (string-match-p "pub" line))
      (should (string-match-p "src/api.rs:1" line))
      (should (string-match-p "Request handling." line)))))

(ert-deftest crate-tree-location-cell-keeps-the-file ()
  "A Location cell shows the path under the source root, and its line."
  (let ((item (crate-tree-item--create :span (list "src/lib.rs" 12))))
    (with-temp-buffer
      (setq-local crate-tree--source-root "/tmp/crate-tree-test/")
      (let ((cell (crate-tree--location-cell item)))
        (should (equal cell "src/lib.rs:12"))
        (should (equal (get-text-property 0 'crate-file cell) "src/lib.rs"))))
    ;; A name without a source root keeps its base name.
    (should (equal (crate-tree--location-cell item) "lib.rs:12")))
  (should (equal (crate-tree--location-cell (crate-tree-item--create)) "")))

(ert-deftest crate-tree-thing-at-point-file ()
  "`thing-at-point' answers the source file of the Location cell."
  (crate-tree-test--with-crate-source
    (with-temp-buffer
      (insert (crate-tree--location-cell
               (crate-tree-item--create :span (list "src/lib.rs" 12))))
      (crate-tree-mode)
      (setq crate-tree--source-root root)
      (goto-char (point-min))
      (should (equal (thing-at-point 'filename) file))
      ;; A relative name needs the directory of the crate.
      (setq crate-tree--source-root nil)
      (should-not (crate-tree--thing-at-point-file)))))

(ert-deftest crate-tree-thing-at-point-file-in-store ()
  "A database row answers the vendored source that the Nix store keeps.
Such a document records an absolute name, so the provider resolves it
without a crate directory, and drops it once the store path goes."
  (let ((file (make-temp-file "crate-tree-store-" nil ".rs")))
    (unwind-protect
        (with-temp-buffer
          (insert (crate-tree--location-cell
                   (crate-tree-item--create :span (list file 12))))
          (crate-tree-mode)
          (goto-char (point-min))
          (should (equal (thing-at-point 'filename) file))
          (should (equal (thing-at-point 'existing-filename) file))
          (delete-file file)
          (should-not (crate-tree--thing-at-point-file)))
      (when (file-exists-p file)
        (delete-file file)))))

(ert-deftest crate-tree-source-root-from-store ()
  "A database tree starts at the crate root that holds its source."
  (crate-tree-test--with-crate-source
    (with-temp-buffer
      (crate-tree-mode)
      (setq-local crate-tree--name "harness")
      (setq-local crate-tree--directory nil)
      (setq-local crate-tree--root
                  (crate-tree-item--create
                   :path "harness" :name "harness" :kind 'module
                   :kind-word "mod" :vis-word "pub" :span (list file 1)))
      (crate-tree--set-source-root)
      (should (equal crate-tree--source-root root))
      (should (equal default-directory root))
      (should (equal (crate-tree--location-cell crate-tree--root)
                     "src/lib.rs:1"))
      (let ((inhibit-read-only t))
        (insert (crate-tree--location-cell crate-tree--root)))
      (goto-char (point-min))
      (should (equal (thing-at-point 'filename) file))
      (should (equal (ffap-file-at-point) "src/lib.rs")))))

(ert-deftest crate-tree-embark-target-file-at-point ()
  "The finder targets the source file, and stays quiet on plain text."
  (crate-tree-test--with-crate-source
    (with-temp-buffer
      (insert (crate-tree--location-cell
               (crate-tree-item--create :span (list "src/lib.rs" 12))))
      (crate-tree-mode)
      (setq crate-tree--source-root root)
      (goto-char (point-min))
      (let ((target (crate-tree--embark-target-file-at-point)))
        (should (eq (car target) 'file))
        (should (equal (cadr target) file))
        (should (equal (cddr target) (cons (point-min) (point-max))))))
    (with-temp-buffer
      (insert "plain text")
      (goto-char (point-min))
      (should-not (crate-tree--embark-target-file-at-point)))))

(ert-deftest crate-tree-mode-toggle-folds ()
  "`TAB' hides the children of the row at point, and a second `TAB' shows them."
  (crate-tree-test--with-buffer
    (crate-tree-test--goto "harness::api")
    (crate-tree-toggle)
    (should (gethash (crate-tree-test--key "harness::api")
                     crate-tree--folded))
    (let ((ids (crate-tree-test--row-ids)))
      (should (member "harness::api" ids))
      (should-not (member "harness::api::net" ids)))
    (crate-tree-test--goto "harness::api")
    (crate-tree-toggle)
    (should (member "harness::api::net" (crate-tree-test--row-ids)))))

(ert-deftest crate-tree-mode-fold-survives-a-filter ()
  "A rebuilt row list keeps the fold of a row that stays."
  (crate-tree-test--with-buffer
    (crate-tree-test--goto "harness::api")
    (crate-tree-toggle)
    (crate-tree-focus "api")
    (crate-tree-reset-filters)
    (should (gethash (crate-tree-test--key "harness::api")
                     crate-tree--folded))
    (should-not (member "harness::api::net" (crate-tree-test--row-ids)))))

(ert-deftest crate-tree-mode-fold-at-the-depth-limit ()
  "A fold at the depth limit toggles the fold set without an error."
  (crate-tree-test--with-buffer
    (crate-tree-set-depth 2)
    (crate-tree-test--goto "harness::api")
    (crate-tree-toggle)
    (should (gethash (crate-tree-test--key "harness::api")
                     crate-tree--folded))
    (crate-tree-test--goto "harness::api")
    (crate-tree-toggle)
    (should-not (gethash (crate-tree-test--key "harness::api")
                         crate-tree--folded))
    (crate-tree-set-depth 9)
    (should (member "harness::api::net" (crate-tree-test--row-ids)))))

(ert-deftest crate-tree-mode-fold-by-the-base-is-kept ()
  "A collapse that `list-mode' made alone survives the next rebuild."
  (crate-tree-test--with-buffer
    (crate-tree-test--goto "harness::api")
    (list-mode-toggle-row)
    (should-not (gethash (crate-tree-test--key "harness::api")
                         crate-tree--folded))
    (crate-tree-reset-filters)
    (should (gethash (crate-tree-test--key "harness::api")
                     crate-tree--folded))
    (should-not (member "harness::api::net" (crate-tree-test--row-ids)))))

(ert-deftest crate-tree-mode-unfold-by-the-base-is-kept ()
  "An expand that `list-mode' made alone survives the next rebuild."
  (crate-tree-test--with-buffer
    (crate-tree-test--goto "harness::api")
    (crate-tree-toggle)
    (crate-tree-test--goto "harness::api")
    (list-mode-expand-row)
    (crate-tree-reset-filters)
    (should-not (gethash (crate-tree-test--key "harness::api")
                         crate-tree--folded))
    (should (member "harness::api::net" (crate-tree-test--row-ids)))))

(ert-deftest crate-tree-mode-reprint-keeps-point ()
  "A reprint that hides rows above point leaves point on its row."
  (crate-tree-test--with-buffer
    (crate-tree-test--goto "harness::Half")
    (let ((id (tabulated-list-get-id)))
      (crate-tree-test--goto "harness::api")
      (crate-tree-toggle)
      (crate-tree-test--goto "harness::Half")
      (should (equal (tabulated-list-get-id) id)))))

(ert-deftest crate-tree-mode-depth ()
  "The depth keys cut the rows below the depth."
  (crate-tree-test--with-buffer
    (crate-tree-set-depth 2)
    (should (= (length (crate-tree-test--row-ids)) 10))
    (crate-tree-set-depth 9)
    (should (member "harness::api::net::connect"
                    (crate-tree-test--row-ids)))))

(ert-deftest crate-tree-mode-sort-cycle ()
  "The sort command cycles through the four keys."
  (crate-tree-test--with-buffer
    (should-not (list-mode-sort-key))
    (crate-tree-sort)
    (should (equal (list-mode-sort-key) '("Name")))
    (should (equal (nth 1 (crate-tree-test--row-ids)) "harness::Alias"))
    (crate-tree-sort)
    (should (equal (car (list-mode-sort-key)) "Kind"))
    (crate-tree-sort)
    (should (equal (car (list-mode-sort-key)) "Vis"))
    (crate-tree-sort)
    (should-not (list-mode-sort-key))))

(ert-deftest crate-tree-mode-reverse-sort ()
  "The reverse command turns the sibling order around."
  (crate-tree-test--with-buffer
    (crate-tree-reverse-sort)
    (should crate-tree--reverse)
    ;; The last declared child of the root that the default kind
    ;; list shows comes first.
    (should (equal (nth 1 (crate-tree-test--row-ids))
                   "harness::Color"))
    (crate-tree-reverse-sort)
    (should-not crate-tree--reverse)))

(ert-deftest crate-tree-mode-public-only ()
  "The public filter drops a non-public row."
  (crate-tree-test--with-buffer
    (crate-tree-toggle-public)
    (should crate-tree--public-only)
    (should-not (member "harness::api::net::handshake"
                        (crate-tree-test--row-ids)))
    (should (member "harness::api::net::connect"
                    (crate-tree-test--row-ids)))))

(ert-deftest crate-tree-mode-kind-filter ()
  "The kind filter shows the named kinds alone."
  (crate-tree-test--with-buffer
    (crate-tree-kind-filter '(module))
    (let ((ids (crate-tree-test--row-ids)))
      (should (member "harness::api" ids))
      (should-not (member "harness::api::net::connect" ids)))
    (crate-tree-kind-filter nil)
    (should (equal (crate-tree-test--row-ids) '("harness")))))

(ert-deftest crate-tree-mode-focus ()
  "The focus keeps the matching subtree."
  (crate-tree-test--with-buffer
    (crate-tree-focus "net")
    (should (equal (crate-tree-test--row-ids)
                   '("harness" "harness::api" "harness::api::net"
                     "harness::api::net::connect"
                     "harness::api::net::handshake"
                     "harness::api::net::Socket"
                     "harness::api::net::Socket::open")))))

(ert-deftest crate-tree-mode-reset-filters ()
  "The reset command drops every filter."
  (crate-tree-test--with-buffer
    (crate-tree-focus "net")
    (crate-tree-toggle-public)
    (crate-tree-kind-filter '(module))
    (crate-tree-reset-filters)
    (should-not crate-tree--focus)
    (should-not crate-tree--public-only)
    (should (equal crate-tree--kinds crate-tree--default-kinds))
    (should (member "harness::api::net::connect"
                    (crate-tree-test--row-ids)))))

(ert-deftest crate-tree-mode-copy-path ()
  "The copy command puts the item path on the kill ring."
  (crate-tree-test--with-buffer
    (let (copied)
      (cl-letf (((symbol-function 'kill-new)
                 (lambda (text) (setq copied text))))
        (crate-tree-test--goto "harness::money::convert")
        (crate-tree-copy-path))
      (should (equal copied "harness::money::convert")))))

(ert-deftest crate-tree-mode-browse-url ()
  "The browse command builds the docs.rs URL of the row."
  (crate-tree-test--with-buffer
    (let (opened)
      (cl-letf (((symbol-function 'browse-url)
                 (lambda (url) (setq opened url))))
        (crate-tree-test--goto "harness::api::net::connect")
        (crate-tree-browse-url))
      (should (equal opened
                     "https://docs.rs/harness/latest/harness/api/net/connect")))))

(ert-deftest crate-tree-mode-visit-without-source ()
  "A row with no source file refuses to jump."
  (crate-tree-test--with-buffer
    (setq-local crate-tree--directory nil)
    (setq-local crate-tree--source-root nil)
    (crate-tree-test--goto "harness::Half::fetch")
    (should-error (crate-tree-visit) :type 'user-error)))

(ert-deftest crate-tree-mode-base-visit ()
  "The inherited visit command reaches `list-row-visit'."
  (crate-tree-test--with-buffer
    (let ((directory (make-temp-file "crate-tree-test" t)))
      (unwind-protect
          (let ((file (expand-file-name "src/api.rs" directory))
                opened)
            (make-directory (file-name-directory file) t)
            (with-temp-file file (insert ""))
            (setq-local crate-tree--source-root
                        (file-name-as-directory directory))
            (cl-letf (((symbol-function 'find-file)
                       (lambda (file) (setq opened file))))
              (crate-tree-test--goto "harness::api")
              (list-mode-visit-row))
            (should (equal opened file)))
        (delete-directory directory t)))))

(ert-deftest crate-tree-mode-visit-source ()
  "The visit command opens the span of the row."
  (crate-tree-test--with-buffer
    (let* ((directory (make-temp-file "crate-tree-test" t))
           (file (expand-file-name "src/lib.rs" directory)))
      (unwind-protect
          (progn
            (make-directory (expand-file-name "src" directory) t)
            (with-temp-file file
              (dotimes (line 100)
                (insert (format "// line %d\n" (1+ line)))))
            (setq-local crate-tree--source-root
                        (file-name-as-directory directory))
            (crate-tree-test--goto "harness::Half::fetch")
            (crate-tree-visit)
            (should (equal (buffer-file-name) file))
            (should (equal (line-number-at-pos)
                           (cadr (crate-tree-item-span
                                  (crate-tree-test--item "fetch"))))))
        (when-let* ((buffer (find-buffer-visiting file)))
          (kill-buffer buffer))
        (delete-directory directory t)))))

(ert-deftest crate-tree-mode-visit-store-source ()
  "A database row opens the vendored source read-only."
  (crate-tree-test--with-crate-source
    (with-temp-file file
      (dotimes (line 100)
        (insert (format "// line %d\n" (1+ line)))))
    (unwind-protect
        (with-temp-buffer
          (crate-tree-mode)
          (setq-local crate-tree--directory nil)
          (setq-local crate-tree--source-root nil)
          (let ((item (crate-tree-item--create
                       :path "harness" :name "harness" :kind 'module
                       :kind-word "mod" :vis-word "pub"
                       :span (list file 12))))
            (cl-letf (((symbol-function 'file-writable-p)
                       (lambda (_) nil)))
              (crate-tree--visit-item item))
            (should (equal (buffer-file-name) file))
            (should buffer-read-only)
            (should (equal (line-number-at-pos) 12))))
      (when-let* ((buffer (find-buffer-visiting file)))
        (kill-buffer buffer)))))

(ert-deftest crate-tree-mode-visit-workspace-span ()
  "A span that rustdoc wrote against the workspace root opens."
  (crate-tree-test--with-buffer
    (let* ((root (make-temp-file "crate-tree-ws-" t))
           (member (expand-file-name "crates/member/" root))
           (relative "crates/member/src/lib.rs")
           (file (expand-file-name relative root)))
      (unwind-protect
          (progn
            (make-directory (expand-file-name "src" member) t)
            (with-temp-file (expand-file-name "Cargo.toml" root)
              (insert "[workspace]\n"))
            (with-temp-file (expand-file-name "Cargo.toml" member)
              (insert "[package]\nname = \"member\"\n"))
            (with-temp-file file
              (dotimes (line 100)
                (insert (format "// line %d\n" (1+ line)))))
            (setq-local crate-tree--directory (directory-file-name member))
            (setq-local crate-tree--source-root nil)
            (crate-tree-test--goto "harness::Half::fetch")
            (crate-tree-visit)
            (should (equal (buffer-file-name) file)))
        (when-let* ((buffer (find-buffer-visiting file)))
          (kill-buffer buffer))
        (delete-directory root t)))))

(ert-deftest crate-tree-source-file-prefers-the-package ()
  "A span relative to the package answers before the workspace root."
  (let* ((root (make-temp-file "crate-tree-ws-" t))
         (member (expand-file-name "crates/member/" root)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "src" member) t)
          (with-temp-file (expand-file-name "Cargo.toml" root)
            (insert "[workspace]\n"))
          (with-temp-file (expand-file-name "Cargo.toml" member)
            (insert "[package]\nname = \"member\"\n"))
          (with-temp-file (expand-file-name "src/lib.rs" member)
            (insert "//\n"))
          (should (equal (crate-tree--source-file member "src/lib.rs")
                         (expand-file-name "src/lib.rs" member)))
          ;; A path that no base holds answers the package directory,
          ;; so the reader still lands in the crate.
          (should (equal (crate-tree--source-file member "src/gone.rs")
                         (expand-file-name "src/gone.rs" member))))
      (delete-directory root t))))

(ert-deftest crate-tree-mode-names-a-missing-document ()
  "A table without rows names why it has none."
  (with-temp-buffer
    (crate-tree-mode)
    (crate-tree--reprint)
    (should (string-match-p "No rustdoc JSON yet" (buffer-string))))
  (with-temp-buffer
    (crate-tree-mode)
    (setq crate-tree--status 'running)
    (crate-tree--reprint)
    (should (string-match-p "build in progress" (buffer-string))))
  (with-temp-buffer
    (crate-tree-mode)
    (setq crate-tree--status "cargo `cargo' is not on `executable-find'")
    (crate-tree--reprint)
    (should (string-match-p "No rustdoc JSON: cargo" (buffer-string)))))

(ert-deftest crate-tree-mode-status-keeps-the-whole-reason ()
  "The row of a failed build keeps its reason in `help-echo'."
  (with-temp-buffer
    (crate-tree-mode)
    (setq crate-tree--status "a reason that no fitted column shows whole")
    (crate-tree--reprint)
    (goto-char (point-min))
    (should (equal (get-text-property (point) 'help-echo)
                   (concat "No rustdoc JSON: a reason that"
                           " no fitted column shows whole")))))

(ert-deftest crate-tree-open-names-why-a-crate-build-cannot-start ()
  "A database crate without a document names the reason.
`crate-doc--json' answers nil and caches the reason, so the table
must read it instead of claiming that no build ran."
  (cl-letf (((symbol-function 'crate-doc--json) #'ignore)
            ((symbol-function 'crate-doc--status-of)
             (lambda (_name) "`nix-build' is not on `executable-find'"))
            ((symbol-function 'crate--display-buffer)
             (lambda (buffer) (set-buffer (get-buffer-create buffer)))))
    (unwind-protect
        (progn
          (crate-tree--open "hayro" nil)
          (should (string-match-p
                   "No rustdoc JSON: `nix-build'"
                   (buffer-substring-no-properties (point-min) (point-max)))))
      (kill-buffer "Crate Tree: hayro"))))

(ert-deftest crate-tree-open-names-a-running-crate-build ()
  "A database crate with a build in flight says so."
  (cl-letf (((symbol-function 'crate-doc--json) #'ignore)
            ((symbol-function 'crate-doc--status-of) (lambda (_name) 'running))
            ((symbol-function 'crate--display-buffer)
             (lambda (buffer) (set-buffer (get-buffer-create buffer)))))
    (unwind-protect
        (progn
          (crate-tree--open "hayro" nil)
          (should (string-match-p
                   "build in progress"
                   (buffer-substring-no-properties (point-min) (point-max)))))
      (kill-buffer "Crate Tree: hayro"))))

(ert-deftest crate-tree-refresh-retries-a-crate-doc-build ()
  "`g' drops the cached document of a database crate before it asks."
  (let ((forgotten nil))
    (cl-letf (((symbol-function 'crate-doc--forget)
               (lambda (name) (setq forgotten name)))
              ((symbol-function 'crate-doc--json) #'ignore)
              ((symbol-function 'crate-doc--status-of) #'ignore)
              ((symbol-function 'crate-tree--apply-json) #'ignore))
      (with-temp-buffer
        (crate-tree-mode)
        (setq crate-tree--name "hayro")
        (crate-tree--refresh)
        (should (equal forgotten "hayro"))))))


;;; Local rustdoc builds

(defun crate-tree-test--metadata (manifest target-directory &optional target-name)
  "Return a `cargo metadata' record for MANIFEST with one library target.
TARGET-DIRECTORY holds the build output, and TARGET-NAME names the
library."
  (let ((package (make-hash-table :test #'equal))
        (target (make-hash-table :test #'equal))
        (json (make-hash-table :test #'equal)))
    (puthash "name" "my_crate" package)
    (puthash "manifest_path" (expand-file-name manifest) package)
    (puthash "name" (or target-name "my_crate") target)
    (puthash "kind" ["lib"] target)
    (puthash "targets" (vector target) package)
    (puthash "target_directory" target-directory json)
    (puthash "packages" (vector package) json)
    json))

(ert-deftest crate-tree-json-file ()
  "The JSON path follows the target directory and the library name."
  (let* ((manifest (expand-file-name "Cargo.toml" "/tmp/mycrate"))
         (metadata (crate-tree-test--metadata manifest "/tmp/target")))
    (should (equal (crate-tree--json-file metadata manifest)
                   "/tmp/target/doc/my_crate.json"))
    ;; The cache wins over the metadata answer.
    (should (equal (crate-tree--json-file metadata manifest "/tmp/cache")
                   "/tmp/cache/doc/my_crate.json"))
    ;; A package without a library target names no JSON.
    (let* ((package (aref (gethash "packages" metadata) 0))
           (target (aref (gethash "targets" package) 0)))
      (puthash "kind" ["bin"] target)
      (should-not (crate-tree--json-file metadata manifest)))))

(ert-deftest crate-tree-doc-arguments ()
  "A crate with a lockfile builds without the network."
  (crate-test--with-local-crate dir
    (should (member "--offline" (crate-tree--doc-arguments dir)))
    (should-not (member "--frozen" (crate-tree--doc-arguments dir)))
    (with-temp-file (expand-file-name "Cargo.lock" dir))
    (should (member "--frozen" (crate-tree--doc-arguments dir)))
    (should-not (member "--offline" (crate-tree--doc-arguments dir)))))

(ert-deftest crate-tree-target-directory ()
  "The cache target keys on the manifest and the lockfile; nil keeps cargo's."
  (crate-test--with-local-crate dir
    (let ((crate-tree-target-directory 'cache))
      (let ((first (crate-tree--target-directory dir)))
        (should (file-name-absolute-p first))
        (should (equal first (crate-tree--target-directory dir)))
        (with-temp-file (expand-file-name "Cargo.lock" dir)
          (insert "# changed\n"))
        (should-not (equal first (crate-tree--target-directory dir)))))
    (let ((crate-tree-target-directory nil))
      (should-not (crate-tree--target-directory dir)))))

(ert-deftest crate-tree-nix-path-prefers-the-defcustom ()
  "The packaged build substitutes the store path of `tree-doc.nix'."
  (let* ((file (make-temp-file "tree-doc-" nil ".nix"))
         (crate-tree-nix-file file))
    (unwind-protect
        (progn
          (should (equal (crate-tree--nix-path) file))
          (setq crate-tree-nix-file (concat file ".absent"))
          (should-not (equal (crate-tree--nix-path) crate-tree-nix-file)))
      (delete-file file))))

(ert-deftest crate-tree-workspace-root-from-metadata ()
  "The metadata answer names the workspace root, not the member."
  (crate-test--with-local-crate dir
    (let ((metadata (make-hash-table :test #'equal)))
      (puthash "workspace_root" "/tmp" metadata)
      (should (equal (crate-tree--workspace-root metadata dir)
                     (directory-file-name (file-truename "/tmp"))))
      (should (equal (crate-tree--workspace-root (make-hash-table) dir)
                     (directory-file-name (file-truename dir)))))))

(ert-deftest crate-tree-nix-start-command ()
  "The sandbox build passes the workspace root, the manifest and the lib."
  (crate-test--with-local-crate dir
    (let* ((process-environment (cons (concat "XDG_CACHE_HOME=" dir)
                                      process-environment))
           (manifest (expand-file-name "Cargo.toml" dir))
           (metadata (crate-tree-test--metadata
                      manifest (expand-file-name "target" dir)))
           (nix-file (make-temp-file "tree-doc-" nil ".nix"))
           (crate-tree--in-flight (make-hash-table :test #'equal))
           (crate-tree--json-cache (make-hash-table :test #'equal))
           (crate-tree--reason (make-hash-table :test #'equal))
           (buffer (get-buffer-create " *crate-tree-test*"))
           command)
      (unwind-protect
          (cl-letf (((symbol-function 'executable-find)
                     (lambda (program)
                       (and (equal program "nix-build") "/bin/nix-build")))
                    ((symbol-function 'crate-local--metadata)
                     (lambda (_) metadata))
                    ((symbol-function 'crate-tree--nix-path)
                     (lambda () nix-file))
                    ((symbol-function 'make-process)
                     (lambda (&rest args)
                       (setq command (plist-get args :command))
                       (get-buffer-create " *crate-tree-process*"))))
            (should (crate-tree--start-nix-build dir buffer))
            (should (equal (seq-take command 2)
                           (list "/bin/nix-build" nix-file)))
            (should (equal (cadr (member "crateDir" command))
                           (directory-file-name (file-truename dir))))
            (should (equal (cadr (member "manifestPath" command))
                           "Cargo.toml"))
            (should (equal (cadr (member "libName" command)) "my_crate"))
            (should (member "-o" command)))
        (kill-buffer buffer)
        (delete-file nix-file)))))

(ert-deftest crate-tree-nix-failure-falls-back-to-cargo ()
  "A sandbox build that fails retries through `cargo doc'."
  (crate-test--with-local-crate dir
    (let* ((manifest (expand-file-name "Cargo.toml" dir))
           (out (generate-new-buffer " *crate-tree-nix-out*"))
           (buffer (get-buffer-create " *crate-tree-test*"))
           fallback)
      (unwind-protect
          (cl-letf (((symbol-function 'process-exit-status) (lambda (_) 1))
                    ((symbol-function 'crate-tree--start-cargo-build)
                     (lambda (&rest args) (setq fallback args) t)))
            (crate-tree--finish-nix-build 'process out buffer dir manifest
                                          "cargo" "/tmp/tree.json")
            (should fallback)
            (should (equal (buffer-name out) crate-tree--nix-log-buffer)))
        (kill-buffer buffer)
        (when (buffer-live-p out)
          (kill-buffer out))))))

(ert-deftest crate-tree-nix-store-path ()
  "The store path that holds a tree.json answers, not a log line."
  (let ((out (generate-new-buffer " *crate-tree-nix-out*")))
    (unwind-protect
        (progn
          (with-current-buffer out
            (insert "building\n/nix/store/aaa-crate-tree-doc\n"))
          (cl-letf (((symbol-function 'file-readable-p)
                     (lambda (file)
                       (equal file
                              "/nix/store/aaa-crate-tree-doc/tree.json"))))
            (should (equal (crate-tree--nix-store-path out)
                           "/nix/store/aaa-crate-tree-doc"))))
      (kill-buffer out))))

(ert-deftest crate-tree-json-cached ()
  "A cached document answers without a build."
  (crate-test--with-local-crate dir
    (let ((crate-tree--json-cache (make-hash-table :test #'equal))
          (json (make-hash-table :test #'equal)))
      (puthash (crate-tree--json-cache-key dir) json crate-tree--json-cache)
      (should (eq (crate-tree--json dir) json)))))

(ert-deftest crate-tree-json-failed-sentinel ()
  "A failed build stays failed instead of retrying, and keeps its reason."
  (crate-test--with-local-crate dir
    (let ((crate-tree--json-cache (make-hash-table :test #'equal))
          (crate-tree--reason (make-hash-table :test #'equal))
          (key (crate-tree--json-cache-key dir)))
      (puthash key :failed crate-tree--json-cache)
      (should-not (crate-tree--json dir))
      (should (eq (gethash key crate-tree--json-cache) :failed))
      (puthash key "a reason" crate-tree--reason)
      (with-temp-buffer
        (should-not (crate-tree--json dir))
        (should (equal crate-tree--status "a reason"))))))

(ert-deftest crate-tree-json-without-manifest ()
  "A directory without a manifest answers nil."
  (let ((directory (make-temp-file "crate-tree-empty" t)))
    (unwind-protect
        (let ((crate-tree--json-cache (make-hash-table :test #'equal)))
          (should-not (crate-tree--json directory)))
      (delete-directory directory t))))

(ert-deftest crate-tree-start-build-without-cargo ()
  "A missing cargo caches the failure and names what to fix."
  (crate-test--with-local-crate dir
    (let ((crate-tree--json-cache (make-hash-table :test #'equal))
          (crate-tree--reason (make-hash-table :test #'equal))
          (crate-cargo-program nil))
      (with-temp-buffer
        (crate-tree-mode)
        (should-not (crate-tree--start-local-build dir (current-buffer)))
        (should (eq (gethash (crate-tree--json-cache-key dir)
                             crate-tree--json-cache)
                    :failed))
        (should (string-match-p "crate-cargo-program"
                                (gethash (crate-tree--json-cache-key dir)
                                         crate-tree--reason)))
        (should (string-match-p "crate-cargo-program" crate-tree--status))
        (crate-tree--reprint)
        (should (string-match-p "crate-cargo-program"
                                (buffer-substring-no-properties
                                 (point-min) (point-max))))))
    ;; A cargo name that resolves to nothing names that name.
    (let ((crate-tree--json-cache (make-hash-table :test #'equal))
          (crate-tree--reason (make-hash-table :test #'equal))
          (crate-cargo-program "/no/such/cargo"))
      (with-temp-buffer
        (crate-tree-mode)
        (should-not (crate-tree--start-local-build dir (current-buffer)))
        (should (string-match-p "no/such/cargo" crate-tree--status))))))

(ert-deftest crate-tree-start-build-without-library-target ()
  "A package without a library target names that fact."
  (crate-test--with-local-crate dir
    (let* ((manifest (crate-local--manifest dir))
           (metadata (crate-tree-test--metadata
                      manifest (expand-file-name "target" dir)))
           (package (aref (gethash "packages" metadata) 0))
           (target (aref (gethash "targets" package) 0))
           (crate-tree--json-cache (make-hash-table :test #'equal))
           (crate-cargo-program "/mock/cargo"))
      (puthash "kind" ["bin"] target)
      (cl-letf (((symbol-function 'executable-find) (lambda (_program) "/mock/cargo"))
                ((symbol-function 'crate-local--metadata)
                 (lambda (_dir) metadata)))
        (with-temp-buffer
          (crate-tree-mode)
          (should-not (crate-tree--start-local-build dir (current-buffer)))
          (should (string-match-p "no library target" crate-tree--status))
          (should (string-match-p "no library target"
                                  (crate-tree--status-message))))))))

(ert-deftest crate-tree-error-line ()
  "A failed build names its cause, not the warning that follows it."
  (with-temp-buffer
    (insert "   Compiling foo v0.1.0\n"
            "error[E0308]: mismatched types\n"
            "  --> src/lib.rs:1:26\n"
            "warning: build failed, waiting for other jobs to finish...\n")
    (should (equal (crate-tree--error-line (current-buffer))
                   "error[E0308]: mismatched types")))
  ;; Without an error line, the last line stays.
  (with-temp-buffer
    (insert "    Finished `dev' profile\n\n")
    (should-not (crate-tree--error-line (current-buffer)))
    (should (equal (crate-tree--failure-line (current-buffer))
                   "Finished `dev' profile"))))

(ert-deftest crate-tree-failure-reason-strips-escapes-and-names-the-log ()
  "The reason names the cause and the buffer that keeps the whole log."
  (with-temp-buffer
    (insert "\033[1m\033[31merror\033[0m\033[1m:\033[0m unresolved link to `Nope'\n"
            "warning: build failed, waiting for other jobs to finish...\n")
    (should (equal (crate-tree--failure-reason (current-buffer) "*crate-tree-build*")
                   (concat "`cargo doc' failed: error: unresolved link to `Nope'"
                           " (log in buffer `*crate-tree-build*')")))))

(ert-deftest crate-tree-finish-build-keeps-the-log-of-a-failure ()
  "A failed build names its cause in the table and keeps its output."
  (crate-test--with-local-crate dir
    (let* ((key (crate-tree--json-cache-key dir))
           (manifest (crate-local--manifest dir))
           (json-file (expand-file-name "doc/my_crate.json" dir))
           (out (generate-new-buffer " *crate-tree-test-build*"))
           (process (make-process :name "crate-tree-test-build"
                                  :command '("false")
                                  :noquery t))
           (crate-tree--json-cache (make-hash-table :test #'equal))
           (crate-tree--reason (make-hash-table :test #'equal))
           (crate-tree--in-flight (make-hash-table :test #'equal)))
      (unwind-protect
          (with-temp-buffer
            (crate-tree-mode)
            (with-current-buffer out
              (insert "error: could not document `my_crate'\n"
                      "warning: build failed, waiting for other jobs to finish...\n"))
            (while (eq (process-status process) 'run)
              (accept-process-output process 0.1))
            (crate-tree--finish-build process out (current-buffer)
                                      key manifest json-file)
            (should (eq (gethash key crate-tree--json-cache) :failed))
            (should (string-match-p "could not document"
                                    (gethash key crate-tree--reason)))
            (should (string-match-p "\\*crate-tree-build\\*" crate-tree--status))
            (should (get-buffer "*crate-tree-build*"))
            (should-not (process-live-p process)))
        (when (get-buffer "*crate-tree-build*")
          (kill-buffer "*crate-tree-build*"))
        (when (buffer-live-p out)
          (kill-buffer out))))))

(ert-deftest crate-tree-finish-build-names-a-missing-document ()
  "A build that exits without JSON names the path it expected."
  (crate-test--with-local-crate dir
    (let* ((key (crate-tree--json-cache-key dir))
           (manifest (crate-local--manifest dir))
           (json-file (expand-file-name "doc/my_crate.json" dir))
           (out (generate-new-buffer " *crate-tree-test-build*"))
           (process (make-process :name "crate-tree-test-build-ok"
                                  :command '("true")
                                  :noquery t))
           (crate-tree--json-cache (make-hash-table :test #'equal))
           (crate-tree--reason (make-hash-table :test #'equal))
           (crate-tree--in-flight (make-hash-table :test #'equal)))
      (unwind-protect
          (with-temp-buffer
            (crate-tree-mode)
            (while (eq (process-status process) 'run)
              (accept-process-output process 0.1))
            (crate-tree--finish-build process out (current-buffer)
                                      key manifest json-file)
            (should (string-match-p "wrote no rustdoc JSON"
                                    (gethash key crate-tree--reason)))
            (should (string-match-p "my_crate.json" crate-tree--status)))
        (when (get-buffer "*crate-tree-build*")
          (kill-buffer "*crate-tree-build*"))
        (when (buffer-live-p out)
          (kill-buffer out))))))

(ert-deftest crate-tree-read-json ()
  "The reader parses a rustdoc document and survives a broken file."
  (let ((file (make-temp-file "crate-tree-json" nil ".json")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "{\"format_version\": 61, \"root\": 0}"))
          (should (equal (gethash "format_version"
                                  (crate-tree--read-json file))
                         61))
          (with-temp-file file
            (insert "not json"))
          (should-not (crate-tree--read-json file)))
      (delete-file file))))

(ert-deftest crate-tree-mode-refresh-local ()
  "A refresh prints the document that the builder answers."
  (crate-tree-test--with-buffer
    (setq-local crate-tree--root nil)
    (setq-local crate-tree--directory "/tmp/somewhere")
    (cl-letf (((symbol-function 'crate-tree--json)
               (lambda (_directory) (crate-tree-test--json)))
              ((symbol-function 'crate-tree--forget-local) #'ignore))
      (crate-tree--refresh))
    (should (equal (car (crate-tree-test--row-ids)) "harness"))))

(ert-deftest crate-tree-mode-refresh-keeps-tree ()
  "A refresh that answers no document keeps the rows of the last one."
  (crate-tree-test--with-buffer
    (let ((before (crate-tree-test--row-ids)))
      (setq-local crate-tree--directory "/tmp/somewhere")
      (cl-letf (((symbol-function 'crate-tree--json) (lambda (_directory) nil))
                ((symbol-function 'crate-tree--forget-local) #'ignore))
        (crate-tree--refresh))
      (should (equal (crate-tree-test--row-ids) before)))))


;;; Commands

(ert-deftest crate-tree-open-database-crate ()
  "A database crate opens its own buffer and reads the Nix document."
  (skip-unless (crate-tree-test--root))
  (crate-tree-test--with-displayed
    (cl-letf (((symbol-function 'crate-doc--json)
               (lambda (_name) (crate-tree-test--json))))
      (crate-tree--open "harness" nil)
      (should (equal (buffer-name displayed) "Crate Tree: harness"))
      (with-current-buffer displayed
        (should (derived-mode-p 'crate-tree-mode))
        (should (equal crate-doc--render-function
                       'crate-tree--render-from-build))
        (should (equal (car (crate-tree-test--row-ids)) "harness"))))))

(ert-deftest crate-tree-open-local-crate ()
  "A local crate names its directory in the buffer name."
  (skip-unless (crate-tree-test--root))
  (crate-tree-test--with-displayed
    (cl-letf (((symbol-function 'crate-tree--json)
               (lambda (_directory) (crate-tree-test--json))))
      (crate-tree--open "my-crate" "/tmp/mycrate/")
      (should (equal (buffer-name displayed)
                     "Crate Tree: my-crate (/tmp/mycrate)"))
      (with-current-buffer displayed
        (should (equal crate-tree--directory "/tmp/mycrate"))
        (should-not crate-doc--render-function)
        (should (equal (car (crate-tree-test--row-ids)) "harness"))))))

(ert-deftest crate-tree-open-keeps-folds ()
  "A second open of the same buffer keeps its fold state."
  (skip-unless (crate-tree-test--root))
  (crate-tree-test--with-displayed
    (cl-letf (((symbol-function 'crate-tree--json)
               (lambda (_directory) (crate-tree-test--json))))
      (crate-tree--open "my-crate" "/tmp/mycrate/")
      (with-current-buffer displayed
        (crate-tree-test--goto "harness::api")
        (crate-tree-toggle))
      (crate-tree--open "my-crate" "/tmp/mycrate/")
      (with-current-buffer displayed
        (should (gethash (crate-tree-test--key "harness::api")
                         crate-tree--folded))
        (should-not (member "harness::api::net"
                            (crate-tree-test--row-ids)))))))

(ert-deftest crate-tree-command-without-crate ()
  "The name command refuses a crate that the database does not hold."
  (cl-letf (((symbol-function 'crate--crate) (lambda (_name) nil)))
    (should-error (crate-tree "nope") :type 'user-error)))

(ert-deftest crate-tree-directory-without-manifest ()
  "The directory command refuses a directory without a Cargo.toml."
  (let ((directory (make-temp-file "crate-tree-no-manifest" t)))
    (unwind-protect
        (should-error (crate-tree-directory directory) :type 'user-error)
      (delete-directory directory t))))

(ert-deftest crate-tree-show-from-detail ()
  "`crate-tree-show' passes the directory of a local buffer and the name of a database one."
  (with-temp-buffer
    (crate-mode)
    (setq-local crate-name "my-crate")
    (setq-local crate-local-path "/tmp/mycrate")
    (let (called)
      (cl-letf (((symbol-function 'crate-tree-directory)
                 (lambda (directory) (setq called directory))))
        (crate-tree-show))
      (should (equal called "/tmp/mycrate"))))
  (with-temp-buffer
    (crate-mode)
    (setq-local crate-name "serde")
    (setq-local crate-local-path nil)
    (let (called)
      (cl-letf (((symbol-function 'crate-tree)
                 (lambda (name) (setq called name))))
        (crate-tree-show))
      (should (equal called "serde")))))

(ert-deftest crate-tree-show-from-browse ()
  "`crate-tree-show' reads the crate of the row in a browse buffer."
  (with-temp-buffer
    (crate-browse-mode)
    (list-mode-set-rows
     (list (crate-browse--entry
            (crate-test--data-hash :name "serde"
                                   :latest_version "1.0.0"
                                   :description "desc"))))
    (goto-char (point-min))
    (let (called)
      (cl-letf (((symbol-function 'crate-tree)
                 (lambda (name) (setq called name))))
        (crate-tree-show))
      (should (equal called "serde")))))

(ert-deftest crate-detail-structure-link-opens-the-tree ()
  "The Structure section holds a typed link that opens the crate tree."
  (let ((crate--data-cache (make-hash-table :test 'equal))
        (crate-doc-enable nil))
    (cl-letf (((symbol-function 'crate--deps) #'ignore)
              ((symbol-function 'crate--dependents) #'ignore))
      (crate-test--with-crate "test-crate"
                              (crate-test--data-hash :name "test-crate")
        (with-temp-buffer
          (crate-mode)
          (crate--render)
          (goto-char (point-min))
          (should (search-forward "Structure" nil t))
          (should (search-forward "open the crate tree" nil t))
          (goto-char (match-beginning 0))
          (let ((value (list-value-at-point)))
            (should (list-link-p value))
            (let (called)
              (cl-letf (((symbol-function 'crate-tree-show)
                         (lambda () (setq called t))))
                (list-value-visit value))
              (should called))))))))

(ert-deftest crate-tree-mode-keymap ()
  "The tree keymap binds the row commands."
  (crate-tree-test--with-buffer
    (should (eq (key-binding (kbd "TAB")) 'crate-tree-toggle))
    (should (eq (key-binding (kbd "s")) 'crate-tree-sort))
    (should (eq (key-binding (kbd "S")) 'crate-tree-reverse-sort))
    (should (eq (key-binding (kbd "RET")) 'crate-tree-visit))
    (should (eq (key-binding (kbd "y")) 'crate-tree-copy-path))
    (should (eq (key-binding (kbd "w")) 'crate-tree-copy-dependency))
    (should (keymapp (key-binding (kbd "f"))))))

(ert-deftest crate-tree-copy-dependency-local ()
  "The copy command reads the version of a local crate record."
  (crate-tree-test--with-buffer
    (let ((record (crate-record-create :name "my-crate"
                                      :latest-version "0.3.0"))
          copied)
      (setq-local crate-tree--name "my-crate")
      (setq-local crate-tree--directory "/tmp/mycrate")
      (cl-letf (((symbol-function 'crate-local--record)
                 (lambda (_directory) record))
                ((symbol-function 'kill-new)
                 (lambda (text) (setq copied text))))
        (crate-tree-copy-dependency))
      (should (equal copied "my-crate = \"0.3.0\"")))))


;;; Bookmarks

(defun crate-tree-test--bookmark-record (props)
  "Return a bookmark record named `Crate tree' with PROPS.
PROPS are (SYMBOL . VALUE) conses, the shape that
`bookmark-prop-get' reads."
  (cons "Crate tree" props))

(ert-deftest crate-tree-bookmark-record ()
  "The mode installs its record function, and the record holds the view state."
  (crate-tree-test--with-buffer
    (let ((key (crate-tree-test--key "harness::api")))
      (should (eq bookmark-make-record-function
                  'crate-tree--bookmark-make-record))
      (puthash key t crate-tree--folded)
      (setq-local crate-tree--kinds '(module))
      (setq-local crate-tree--public-only t)
      (setq-local crate-tree--focus "api")
      (setq-local crate-tree--max-depth 1)
      (list-mode-set-sort "Name")
      (setq-local crate-tree--reverse t)
      (crate-tree--reprint t)
      (crate-tree-test--goto "harness::api")
      (let ((record (crate-tree--bookmark-make-record)))
        (should (equal (car record) "Crate tree: harness"))
        (should (eq (bookmark-prop-get record 'handler)
                    'crate-tree-bookmark-jump))
        (should (equal (bookmark-prop-get record 'crate) "harness"))
        (should-not (bookmark-prop-get record 'directory))
        (should (equal (bookmark-prop-get record 'folds) (list key)))
        (should (equal (bookmark-prop-get record 'kinds) '(module)))
        (should (bookmark-prop-get record 'public))
        (should (equal (bookmark-prop-get record 'focus) "api"))
        (should (equal (bookmark-prop-get record 'depth) 1))
        (should (equal (bookmark-prop-get record 'sort) '("Name")))
        (should (bookmark-prop-get record 'reverse))
        (should (equal (bookmark-prop-get record 'row) key))))))

(ert-deftest crate-tree-bookmark-handler-type ()
  "The handler names its own type in the bookmark menu."
  (should (equal (get 'crate-tree-bookmark-jump 'bookmark-handler-type)
                 "Crate tree")))

(ert-deftest crate-tree-bookmark-jump-database ()
  "A jump restores the folds, the filters and the row at point."
  (skip-unless (crate-tree-test--root))
  (let* ((key (crate-tree-test--key "harness::api"))
         (record (crate-tree-test--bookmark-record
                  `((handler . crate-tree-bookmark-jump)
                    (crate . "harness")
                    (directory)
                    (folds . (,key))
                    (kinds . (module))
                    (public . t)
                    (focus . "api")
                    (depth . 1)
                    (sort . ("Name" . nil))
                    (row . ,key)))))
    (crate-tree-test--with-displayed
      (cl-letf (((symbol-function 'crate-doc--json)
                 (lambda (_name) (crate-tree-test--json))))
        (crate-tree-bookmark-jump record)
        (with-current-buffer displayed
          (should crate-tree--public-only)
          (should (equal crate-tree--kinds '(module)))
          (should (equal crate-tree--focus "api"))
          (should (equal crate-tree--max-depth 1))
          (should (equal (list-mode-sort-key) '("Name")))
          (should-not crate-tree--reverse)
          (should (gethash key crate-tree--folded))
          (should (equal (tabulated-list-get-id) key)))))))

(ert-deftest crate-tree-bookmark-jump-local ()
  "A jump with a directory reopens that checkout."
  (skip-unless (crate-tree-test--root))
  (crate-test--with-local-crate dir
    (let* ((key (crate-tree-test--key "harness"))
           (record (crate-tree-test--bookmark-record
                    `((handler . crate-tree-bookmark-jump)
                      (crate . "my-crate")
                      (directory . ,dir)
                      (folds)
                      (kinds . (module))
                      (row . ,key)))))
      (crate-tree-test--with-displayed
        (cl-letf (((symbol-function 'crate-tree--json)
                   (lambda (_directory) (crate-tree-test--json))))
          (crate-tree-bookmark-jump record)
          (with-current-buffer displayed
            (should (equal (buffer-name)
                           (format "Crate Tree: my-crate (%s)"
                                   (directory-file-name dir))))
            (should (equal (tabulated-list-get-id) key))))))))

(ert-deftest crate-tree-bookmark-jump-missing-directory ()
  "A jump to a crate directory that left the disk refuses to open."
  (let ((record (crate-tree-test--bookmark-record
                 '((handler . crate-tree-bookmark-jump)
                   (crate . "my-crate")
                   (directory . "/nonexistent/crate")
                   (folds)))))
    (should-error (crate-tree-bookmark-jump record) :type 'user-error)))

(ert-deftest crate-tree-bookmark-stale-fold ()
  "A fold key that the rebuilt tree lacks hides nothing."
  (skip-unless (crate-tree-test--root))
  (let* ((key (crate-tree-test--key "harness::api"))
         (record (crate-tree-test--bookmark-record
                  `((handler . crate-tree-bookmark-jump)
                    (crate . "harness")
                    (directory)
                    (folds . ("harness::gone"))
                    (row . ,key)))))
    (crate-tree-test--with-displayed
      (cl-letf (((symbol-function 'crate-doc--json)
                 (lambda (_name) (crate-tree-test--json))))
        (crate-tree-bookmark-jump record)
        (with-current-buffer displayed
          (should (gethash "harness::gone" crate-tree--folded))
          (should (member (crate-tree-test--key "harness::api::net")
                          (mapcar #'car tabulated-list-entries))))))))

;;; The `cargo-modules structure' format

(ert-deftest crate-tree-structure-matches-cargo-modules ()
  "The rendered tree matches the `cargo-modules structure' golden file."
  (crate-tree-test--with-root
    (let ((golden (crate-tree-test--fixture-file
                   "fixtures/harness.structure.txt")))
      (skip-unless (file-readable-p golden))
      (should (equal (crate-tree--structure-text root)
                     (with-temp-buffer
                       (insert-file-contents golden)
                       (buffer-string)))))))

(ert-deftest crate-tree-command-modes ()
  "Tree commands name `crate-tree-mode'; launchers stay global."
  (dolist (command '(crate-tree-copy-dependency
                     crate-tree--refresh
                     crate-tree-fold
                     crate-tree-unfold
                     crate-tree-toggle
                     crate-tree-mouse-toggle
                     crate-tree-set-depth
                     crate-tree-sort
                     crate-tree-reverse-sort
                     crate-tree-toggle-public
                     crate-tree-kind-filter
                     crate-tree-focus
                     crate-tree-reset-filters
                     crate-tree-copy-path
                     crate-tree-browse-url
                     crate-tree-visit))
    (should (equal (command-modes command) '(crate-tree-mode))))
  (dolist (command '(crate-tree crate-tree-directory crate-tree-bookmark-jump))
    (should-not (command-modes command))))

(provide 'crate-tree-test)

;;; crate-tree-test.el ends here
