;;; crate-test-helper.el --- Shared fixtures for the crate test suites -*- lexical-binding: t -*-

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

;; Shared fixtures and stubs for the crate ERT suites.  The file name
;; does not match `*-test.el' on purpose: the Nix checkPhase loads the
;; suite files through a `test/*-test.el' glob, and a helper that
;; matched the glob would run as an empty test file.  Each suite
;; requires this feature by name instead.

;;; Code:

(require 'crate)
(require 'cl-lib)

(defun crate-test--sqlite-db (&rest entries)
  "Create a temporary SQLite database with mock crate data.
ENTRIES are (KEY . PLIST) pairs where PLIST contains keyword-value
pairs like :description \"foo\".  Returns the path to the .db file."
  (let ((dbpath (make-temp-file "crate-test-" nil ".db"))
        db)
    (setq db (sqlite-open dbpath))
    (sqlite-execute db "CREATE TABLE crates (
  name TEXT PRIMARY KEY,
  display_name TEXT NOT NULL,
  description TEXT,
  documentation TEXT,
  homepage TEXT,
  repository TEXT,
  created_at TEXT,
  updated_at TEXT,
  latest_version TEXT,
  license TEXT,
  downloads INTEGER NOT NULL DEFAULT 0,
  trustpub_only INTEGER NOT NULL DEFAULT 0
) STRICT, WITHOUT ROWID")
    (sqlite-execute db "CREATE TABLE dependencies (
  id INTEGER PRIMARY KEY,
  crate_name TEXT NOT NULL,
  dep_name TEXT NOT NULL,
  req TEXT NOT NULL,
  kind TEXT NOT NULL DEFAULT 'normal',
  optional INTEGER NOT NULL DEFAULT 0
) STRICT")
    (dolist (e entries)
      (let* ((plist (cdr e))
             (name (car e))
             (desc (plist-get plist :description))
             (homepage (plist-get plist :homepage))
             (documentation (plist-get plist :documentation))
             (repository (plist-get plist :repository))
             (created_at (plist-get plist :created_at))
             (updated_at (plist-get plist :updated_at))
             (version (plist-get plist :latest_version))
             (license (plist-get plist :license))
             (downloads (or (plist-get plist :downloads) 0)))
        (sqlite-execute db "INSERT INTO crates VALUES (?,?,?,?,?,?,?,?,?,?,?,?)"
                        (list name name desc documentation homepage
                              repository created_at updated_at
                              version license downloads 0))))
    (sqlite-close db)
    dbpath))

(defun crate-test--data-hash (&rest props)
  "Build a mock `crate-record' from PROPS.
PROPS are alternating keyword-value pairs like :description \"foo\".
Returns a record suitable for binding to `crate-data'."
  (cl-flet ((get (key) (crate--json-value (plist-get props key))))
    (crate-record-create
     :name (get :name)
     :display-name (get :display_name)
     :description (get :description)
     :documentation (get :documentation)
     :homepage (get :homepage)
     :repository (get :repository)
     :created-at (get :created_at)
     :updated-at (get :updated_at)
     :latest-version (get :latest_version)
     :license (get :license)
     :downloads (get :downloads)
     :path (get :path)
     :dependencies (get :dependencies))))

(defun crate-test--deps (&rest rows)
  "Return a list of `crate-dependency' from ROWS.
Each row has the shape `(NAME REQ KIND OPTIONAL SOURCE)'."
  (mapcar (lambda (row)
            (crate-dependency-create
             :name (nth 0 row)
             :req (nth 1 row)
             :kind (nth 2 row)
             :optional (nth 3 row)
             :source (nth 4 row)))
          rows))

(cl-defun crate-test--crate-table (&rest entries)
  "Build a hash table of mock crate records keyed by crate name.
ENTRIES are (KEY . PLIST) pairs where PLIST contains keyword-value
pairs like :description \"foo\".  Returns a hash table suitable as
the return value of `crate--list'."
  (let ((table (make-hash-table :test 'equal)))
    (dolist (e entries table)
      (let* ((key (car e))
             (props (copy-sequence (cdr e)))
             (props (if (plist-member props :name)
                        props
                      (append props (list :name key)))))
        (puthash key (apply #'crate-test--data-hash props) table)))))

(defun crate-test--cache-crate (name &rest props)
  "Store a mock crate record for NAME in `crate--data-cache'.
PROPS are keyword-value pairs like `crate-test--data-hash'.  The
record answers `crate--crate' without a database, keyed the way
`crate--crate' keys its cache."
  (let ((props (copy-sequence props)))
    (unless (plist-member props :name)
      (setq props (append props (list :name name))))
    (puthash (list 'crate crate-data-path (crate--canonical-name name))
             (apply #'crate-test--data-hash props)
             crate--data-cache)))

(defun crate-test--insert-dependents (dbpath names)
  "Insert a `dependencies' row into DBPATH for each name in NAMES.
Each row records that the named crate depends on serde.  DBPATH
comes from `crate-test--sqlite-db'."
  (let ((db (sqlite-open dbpath)))
    (unwind-protect
        (dolist (name names)
          (sqlite-execute db
                          "INSERT INTO dependencies (crate_name, dep_name, req)
                           VALUES (?, 'serde', '^1')"
                          (list name)))
      (sqlite-close db))))

(defmacro crate-test--with-crate (name data &rest body)
  "Bind `crate-name' to NAME and `crate-data' to DATA, then evaluate BODY.
DATA should be a `crate-record' or nil."
  (declare (indent 2))
  `(let ((record ,data))
     (when (and (crate-record-p record) (null (crate-record-name record)))
       (setf (crate-record-name record) ,name))
     (let ((crate-name ,name)
           (crate-data record))
       ,@body)))

(defun crate-test--cargo-dependency (name &rest props)
  "Return one `cargo metadata' dependency for crate NAME.
PROPS are keyword-value pairs: :req (default \"*\"), :kind (default
JSON null, which means a normal dependency), :optional (default
false), :path and :source (both default JSON null)."
  (let ((dep (make-hash-table :test #'equal)))
    (puthash "name" name dep)
    (puthash "req" (or (plist-get props :req) "*") dep)
    (puthash "kind" (or (plist-get props :kind) :null) dep)
    (puthash "optional" (if (plist-get props :optional) t :false) dep)
    (puthash "path" (or (plist-get props :path) :null) dep)
    (puthash "source" (or (plist-get props :source) :null) dep)
    dep))

(defun crate-test--cargo-package (manifest &rest props)
  "Return one `cargo metadata' package whose manifest is MANIFEST.
PROPS are keyword-value pairs.  :name defaults to \"my-crate\" and
:version to \"0.3.0\".  :description, :license, :repository,
:homepage and :documentation all default to JSON null, and
:dependencies takes a list of `crate-test--cargo-dependency'
values."
  (let ((package (make-hash-table :test #'equal)))
    (puthash "name" (or (plist-get props :name) "my-crate") package)
    (puthash "version" (or (plist-get props :version) "0.3.0") package)
    (puthash "manifest_path" manifest package)
    (dolist (key '("description" "license" "repository"
                   "homepage" "documentation"))
      (puthash key (or (plist-get props (intern (concat ":" key))) :null)
               package))
    (puthash "dependencies" (vconcat (plist-get props :dependencies)) package)
    package))

(defun crate-test--cargo-metadata (manifest &rest props)
  "Return parsed `cargo metadata' JSON for the package at MANIFEST.
PROPS are the pairs of `crate-test--cargo-package'.  The JSON makes
a round trip through `json-serialize', so the result has the shape
that `json-parse-buffer' answers, keywords for null included.  A
non-nil :workspace-mate joins a second package of the same
workspace, so a test can check how the member is picked."
  (let ((json (make-hash-table :test #'equal))
        (packages (list (apply #'crate-test--cargo-package manifest props))))
    (when (plist-get props :workspace-mate)
      (setq packages (append packages
                             (list (crate-test--cargo-package
                                    (plist-get props :workspace-mate)
                                    :name "workspace-mate")))))
    (puthash "packages" (vconcat packages) json)
    (json-parse-string (json-serialize json))))

(defmacro crate-test--with-local-crate (dir &rest body)
  "Create a crate directory, bind DIR to it and evaluate BODY.
DIR is a fresh temporary directory that holds a `Cargo.toml', and
`crate-local--metadata' answers a fixed record while BODY runs.
The directory is deleted afterwards."
  (declare (indent 1))
  `(let ((,dir (make-temp-file "crate-local-" t)))
     (unwind-protect
         (progn
           (with-temp-file (expand-file-name "Cargo.toml" ,dir)
             (insert "[package]\nname = \"my-crate\"\n"))
           ,@body)
       (delete-directory ,dir t))))

(provide 'crate-test-helper)
;;; crate-test-helper.el ends here
