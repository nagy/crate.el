;;; crate.el --- Browse Rust crates offline -*- lexical-binding: t -*-

;; Copyright (C) 2025-2026  Daniel Nagy

;; SPDX-License-Identifier: AGPL-3.0-or-later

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

;; Author: Daniel Nagy <danielnagy@posteo.de>
;; Version: 0.1.0
;; Keywords: tools
;; URL: https://github.com/nagy/crate.el
;; Package-Requires: ((emacs "31.1") (magit-section "3.0.0") (list-mode "0.1.0"))

;;; Commentary:

;; This package provides an interactive interface for browsing Rust
;; crates from a local crates.io SQLite database, and a detail view of
;; a local crate directory.
;;
;; Data sources are configurable via `defcustom':
;;
;;   - `crate-data-path'  -- Path to a crates-io.db SQLite database.
;;
;; Commands:
;;
;;   M-x find-crate  -- look up a Rust crate by name
;;   M-x crate-visit-directory -- show the crate of a local directory
;;   M-x crate-copy-dependency -- copy a Cargo.toml dependency line
;;   M-x crate-install-cargo-toml-capf -- crate names in Cargo.toml
;;
;; Deep integration:
;;
;;   - `crate-mode' (major mode) powers the detail buffer with
;;     bookmark support.  The buffer prints a `list-mode' detail map,
;;     so fields align, sections fold, and typed URL, path and link
;;     values open through `list-value-visit'.
;;
;;   - `crate-install-browse-url-handler' registers a handler so
;;     that crates.io URLs opened with `browse-url' are redirected
;;     to `find-crate'.
;;
;;   - `find-crate' and `crate-browse-crates' share one
;;     `list-collection' from `list-mode-collection'; its search queries
;;     SQLite per input, and the same declaration serves the CAPF and
;;     the tree prompt.
;;
;;   - Org link support for `crate:' links via `ol-crate'.
;;
;; Usage:
;;
;;   (crate-install-browse-url-handler)

;;; Code:

(require 'bookmark)
(require 'json)
(require 'button)
(require 'cl-lib)
(require 'goto-addr)
(require 'list-mode-collection)
(require 'list-mode-detail)
(require 'url-parse)
(require 'seq)



(defvar browse-url-default-handlers)
(defvar thing-at-point-provider-alist)

(declare-function list-mode--window-size-changed "list-mode" (frame))
(declare-function list-mode-evil-mode "list-mode-evil" (&optional arg))

(defvar-local crate-name nil)
(defvar-local crate-data nil)
(defvar-local crate-local-path nil)

(defgroup crate nil
  "Browse Rust crates from a local SQLite database."
  :group 'tools
  :prefix "crate-"
  :link '(url-link :tag "Repository" "https://github.com/nagy/crate.el"))

(defcustom crate-data-path nil
  "Path to a crates-io.db SQLite database.
The database should contain a `crates' table with columns:
name, display_name, description, documentation, homepage,
repository, created_at, updated_at.

Lookups use canonical names (see `crate--canonical-name').

All caches key on this path, so changing it — even via plain
`setq' — serves fresh data with no `crate-refresh-cache' call."
  :type 'file
  :group 'crate)

;; NIX-EMACS-PROGRAM: crate-cargo-program cargo cargo
(defcustom crate-cargo-program "cargo"
  "Cargo executable that `crate-visit-directory' runs.
The Nix build substitutes the store path of the packaged cargo.
Set it to nil to turn the local-crate command off."
  :type '(choice (const :tag "Off" nil)
                 (file :tag "Cargo executable"))
  :group 'crate)


;; NIX-EMACS-PROGRAM: crate-rustc-program rustc rustc
(defcustom crate-rustc-program "rustc"
  "Rustc executable that the crate tree mode runs.
Cargo runs the compiler that this name reaches, and the Nix build
substitutes the store path of the packaged rustc.  Set it to nil to
let cargo pick the compiler that sits beside it."
  :type '(choice (const :tag "Cargo default" nil)
                 (file :tag "Rustc executable"))
  :group 'crate)

(defconst crate--crates-io-url "https://crates.io/crates/")

(defcustom crate-annotation-width 70
  "Maximum width of the description annotation."
  :type 'integer
  :group 'crate)

(defcustom crate-completion-limit 200
  "Maximum number of crate names one completion query returns.
A short prefix matches tens of thousands of names, and every
candidate costs a row fetch, so the query stops here.  Set it to
nil to fetch every match."
  :type '(choice (const :tag "Every match" nil) integer)
  :group 'crate)

(defcustom crate-dependents-limit 200
  "Maximum number of dependents the Dependents section lists.
serde has 135 172 dependents, and one button per dependent takes
1.3 s to render.  Set it to nil to list every dependent."
  :type '(choice (const :tag "Every dependent" nil) integer)
  :group 'crate)

(defcustom crate-browse-name-min-width 20
  "Smallest width of the Crate column."
  :type 'integer
  :group 'crate)

(defcustom crate-browse-description-min-width 30
  "Width that the Description column keeps when the columns shrink."
  :type 'integer
  :group 'crate)

(defcustom crate-browse-version-max-width 28
  "Widest Version column of a browse table."
  :type 'integer
  :group 'crate)

(defcustom crate-browse-refit-max-entries 2000
  "Largest crate table that refits its columns after a window resize.
A refit reprints the table, so a full crates.io dump would stall on
every frame resize.  Set it to nil to refit every table."
  :type '(choice (const :tag "Every table" nil) integer)
  :group 'crate)


(defun crate--canonical-name (name)
  "Return the canonical lookup form of crate NAME."
  (declare (pure t) (side-effect-free t))
  (downcase (string-replace "-" "_" name)))


(defcustom crate-repository-directory nil
  "Directory for local crate repository checkouts.
A string is the base directory of the checkouts, a function maps
each repository URL to a directory, and nil turns the mapping off."
  :type '(choice (const :tag "Off" nil)
                 (directory :tag "Base directory")
                 (function :tag "Mapping function"))
  :group 'crate)

(defcustom crate-visit-hook nil
  "Hook run after a crate buffer opens.
Runs in the crate buffer, after `crate-name', `crate-data' and
`crate-local-path' are set and the buffer rendered.  `find-crate'
and `crate-visit-directory' both run it."
  :type 'hook
  :group 'crate)

(defcustom crate-display-buffer-action nil
  "Display action for the `find-crate' detail buffer.
nil keeps `switch-to-buffer'.  Any other value goes to
`pop-to-buffer' as its display action."
  :type '(choice (const :tag "Selected window" nil) function)
  :group 'crate)

(defcustom crate-goto-address t
  "Non-nil if a detail buffer links the URLs in its text."
  :type 'boolean
  :group 'crate)

(defcustom crate-detail-fields
  '((name . "Name")
    (description . "Description")
    (homepage . "Homepage")
    (repository . "Repository")
    (documentation . "Documentation")
    (latest_version . "Version")
    (license . "License")
    (downloads . "Downloads")
    (updated_at . "Updated"))
  "Fields of a crate detail buffer, in display order.
Each entry pairs a key of the `crates' table with the label of its
line."
  :type '(alist :key-type symbol :value-type string)
  :group 'crate)

(defconst crate--other-window-action
  '((display-buffer-reuse-window display-buffer-pop-up-window)
    (inhibit-same-window . t))
  "Display action that never uses the selected window.")

(defun crate--display-buffer (buffer)
  "Show BUFFER through `crate-display-buffer-action'."
  (if crate-display-buffer-action
      (pop-to-buffer buffer crate-display-buffer-action)
    (switch-to-buffer buffer)))

;;; Data model

(defun crate--json-value (value)
  "Return VALUE unless it is nil or JSON null."
  (declare (pure t) (side-effect-free t))
  (and value (not (eq value :null)) value))

(cl-defstruct (crate-record (:constructor crate-record-create))
  "One Rust crate record.
NAME is the published crate name and DISPLAY-NAME the display name.
DESCRIPTION, DOCUMENTATION, HOMEPAGE, REPOSITORY, CREATED-AT,
UPDATED-AT, LATEST-VERSION, LICENSE and DOWNLOADS hold the metadata
fields.  PATH is the directory of a local crate, or nil for a
database crate.  DEPENDENCIES is the list of `crate-dependency'
objects of a local crate, or nil."
  name display-name description documentation homepage repository
  created-at updated-at latest-version license downloads path dependencies)

(cl-defstruct (crate-dependency (:constructor crate-dependency-create))
  "One dependency of a crate.
NAME is the dependency crate name and REQ its version requirement.
KIND is `normal', `dev' or `build', OPTIONAL is non-nil for an
optional dependency, and SOURCE is a `(KIND . TARGET)' cons for a
path or git dependency, or nil."
  name req kind optional source)

(defun crate-record-field (record key)
  "Return the value that RECORD holds for KEY, or nil."
  (declare (side-effect-free t))
  (crate--json-value
   (pcase key
     ('name (crate-record-name record))
     ('display_name (crate-record-display-name record))
     ('description (crate-record-description record))
     ('documentation (crate-record-documentation record))
     ('homepage (crate-record-homepage record))
     ('repository (crate-record-repository record))
     ('created_at (crate-record-created-at record))
     ('updated_at (crate-record-updated-at record))
     ('latest_version (crate-record-latest-version record))
     ('license (crate-record-license record))
     ('downloads (crate-record-downloads record))
     ('path (crate-record-path record))
     ('dependencies (crate-record-dependencies record))
     (_ nil))))

;;; Cache

(defvar crate--data-cache (make-hash-table :test #'equal)
  "Cache of crate data keyed by database path.")

(defconst crate--crates-columns
  '(name display_name description documentation homepage repository
         created_at updated_at latest_version license downloads))

(defconst crate--crates-sql
  (format "SELECT %s FROM crates"
          (mapconcat #'symbol-name crate--crates-columns ", ")))

(defconst crate--crate-sql
  (format "SELECT %s FROM crates WHERE name IN (?, ?)"
          (mapconcat #'symbol-name crate--crates-columns ", ")))

(defun crate--crate-spellings (name)
  "Return the published spellings that crate NAME can have.
No published name mixes both separators, and no two names share a
canonical form, so two spellings reach every crate of a full dump
of 358 423 names."
  (declare (side-effect-free t))
  (let ((canonical (crate--canonical-name name)))
    (list canonical (string-replace "_" "-" canonical))))

(defun crate-record-from-row (row)
  "Return a `crate-record' built from the `crates' table ROW.
A nil value leaves its field nil, and downloads default to 0."
  (declare (side-effect-free t))
  (let ((values (cl-loop for column in crate--crates-columns
                         for value in row
                         collect (cons column (crate--json-value value)))))
    (cl-flet ((get (column) (cdr (assq column values))))
      (crate-record-create
       :name (get 'name)
       :display-name (get 'display_name)
       :description (get 'description)
       :documentation (get 'documentation)
       :homepage (get 'homepage)
       :repository (get 'repository)
       :created-at (get 'created_at)
       :updated-at (get 'updated_at)
       :latest-version (get 'latest_version)
       :license (get 'license)
       :downloads (or (get 'downloads) 0)))))

(defun crate--list ()
  "Load every crate from the SQLite database at `crate-data-path'.
Returns nil if the file is missing or cannot be read.

A full crates.io dump holds 358 423 rows, so this builds 358 423
records: 1.8 s and 647 MiB.  A single-crate lookup reads
`crate--crate' instead."
  (let ((cached
         (with-memoization (gethash (list 'data crate-data-path) crate--data-cache)
           (if (and crate-data-path (file-exists-p crate-data-path))
               (condition-case nil
                   (let* ((db (sqlite-open crate-data-path))
                          ;; `unwind-protect', never `prog1': a failed
                          ;; query must not leak the handle.
                          (rows (unwind-protect
                                    (sqlite-select db crate--crates-sql)
                                  (sqlite-close db)))
                          (table (make-hash-table :test #'equal)))
                     (dolist (row rows)
                       (let ((entry (crate-record-from-row row)))
                         (puthash (crate--canonical-name (nth 0 row)) entry table)))
                     table)
                 (error :failed))
             :failed))))
    (unless (eq cached :failed)
      cached)))

(defun crate--crate (name)
  "Return the crates-table record for crate NAME, or nil.
One lookup through the `name' primary-key btree costs 0.07 ms on a
full crates.io dump, so this scales where `crate--list' does not."
  (let* ((canonical (crate--canonical-name name))
         (key (list 'crate crate-data-path canonical))
         (cached (with-memoization (gethash key crate--data-cache)
                   (or (crate--crate-query canonical) :failed))))
    (unless (eq cached :failed)
      cached)))

(defun crate--crate-query (name)
  "Return the crates-table record for NAME from SQLite, without the cache."
  (when (and crate-data-path (file-exists-p crate-data-path))
    (condition-case nil
        (let ((db (sqlite-open crate-data-path)))
          ;; `unwind-protect', never `prog1'.
          (unwind-protect
              (when-let* ((row (car (sqlite-select db crate--crate-sql
                                                   (crate--crate-spellings name)))))
                (crate-record-from-row row))
            (sqlite-close db)))
      (error nil))))

(defun crate--database-readable-p ()
  "Return non-nil when `crate-data-path' answers a query.
A missing file and a file that is not a database both answer nil."
  (and crate-data-path
       (file-exists-p crate-data-path)
       (condition-case nil
           (let ((db (sqlite-open crate-data-path)))
             (unwind-protect
                 (progn (sqlite-select db "SELECT name FROM crates LIMIT 1") t)
               (sqlite-close db)))
         (error nil))))


;;; Local Crates

;; A local crate is a directory that holds a `Cargo.toml', so it has
;; no row in the crates.io database.  `cargo metadata' answers the
;; fields and the dependency list of that directory, and the command
;; maps the answer onto the same record that a database row builds, so
;; every section inserter works on both sources unchanged.

(defun crate-local--manifest (dir)
  "Return the manifest path of the Cargo package in DIR."
  (declare (pure t) (side-effect-free t))
  (expand-file-name "Cargo.toml" (file-name-as-directory (expand-file-name dir))))

(defun crate-local--metadata (dir)
  "Return the `cargo metadata' JSON of the package in DIR, or nil.
`--no-deps' resolves no dependency and downloads nothing, and
`--offline' guarantees that promise."
  (when-let* ((program crate-cargo-program)
              (cargo (executable-find program)))
    (with-temp-buffer
      (when (eq 0 (let ((default-directory
                         (file-name-as-directory (expand-file-name dir))))
                    (call-process cargo nil '(t nil) nil
                                  "metadata" "--no-deps" "--offline"
                                  "--format-version" "1")))
        (goto-char (point-min))
        (condition-case nil
            (json-parse-buffer)
          (error nil))))))

(defun crate-local--truename (path)
  "Return PATH with every symlink resolved.
`cargo metadata' answers canonical paths, so a directory that a
reader reaches through a symlink must read the same name here."
  (declare (pure t) (side-effect-free t))
  (file-truename (expand-file-name path)))

(defun crate-local--package (json manifest)
  "Return the package of `cargo metadata' JSON that MANIFEST names.
A directory inside a workspace answers every package of that
workspace, so the package whose `manifest_path' is MANIFEST wins.
A virtual workspace root names no package, so this answers nil."
  (declare (side-effect-free t))
  (when-let* ((packages (gethash "packages" json)))
    (seq-find (lambda (package)
                (equal (crate-local--truename
                        (gethash "manifest_path" package))
                       (crate-local--truename manifest)))
              packages)))

(defun crate-local--package-directory (package)
  "Return the directory of `cargo metadata' PACKAGE."
  (declare (pure t) (side-effect-free t))
  (directory-file-name
   (file-name-directory (crate-local--truename
                         (gethash "manifest_path" package)))))

(defun crate-local--choose-member (json dir)
  "Read one member of the workspace that JSON answers for DIR.
The prompt shows the name of every member and its directory,
relative to DIR.  A package of a workspace root reads as that
member, which is why the caller must not fall back to one."
  (let ((members (mapcar (lambda (package)
                           (cons (format "%s (%s)"
                                         (gethash "name" package)
                                         (file-relative-name
                                          (crate-local--package-directory
                                           package)
                                          (crate-local--truename dir)))
                                 package))
                         (append (gethash "packages" json) nil))))
    (cdr (assoc (completing-read "Workspace member: " members nil t)
                members))))

(defun crate-local--resolve-directory (dir)
  "Return the crate directory that DIR names, or nil.
DIR that holds a package answers its own name.  A virtual
workspace root prompts for one member and answers the directory of
that member, so the buffer, its bookmark and the rustdoc build all
read a manifest that holds a package."
  (let* ((dir (file-name-as-directory (expand-file-name dir)))
         (json (crate-local--metadata dir)))
    (when json
      (if (crate-local--package json (crate-local--manifest dir))
          dir
        (when-let* ((member (crate-local--choose-member json dir)))
          (file-name-as-directory
           (crate-local--package-directory member)))))))

(defun crate-local--git-url (source)
  "Return the web URL that git SOURCE names."
  (declare (pure t) (side-effect-free t))
  (let ((url (string-remove-prefix "git+" source)))
    (if-let* ((hash (string-search "#" url)))
        (substring url 0 hash)
      url)))

(defun crate-local--dependency-row (dep dir)
  "Return a `crate-dependency' for the `cargo metadata' dependency DEP.
SOURCE names where the code of a path or a git dependency lives.
Cargo answers a path as an absolute name, so the row makes it
relative to DIR."
  (declare (side-effect-free t))
  (let ((kind (gethash "kind" dep))
        (optional (gethash "optional" dep))
        (path (gethash "path" dep))
        (source (gethash "source" dep)))
    (crate-dependency-create
     :name (gethash "name" dep)
     :req (gethash "req" dep)
     :kind (if (or (null kind) (eq kind :null)) "normal" kind)
     :optional (if (eq optional t) t 0)
     :source (cond
              ((stringp path)
               (cons "path" (file-relative-name
                              path (crate-local--truename dir))))
              ((and (stringp source) (string-prefix-p "git+" source))
               (cons "git" (crate-local--git-url source)))))))

(defun crate-record-from-cargo (package dir)
  "Return a `crate-record' from `cargo metadata' PACKAGE in DIR.
The record includes the `path' field, which a reader can show by
adding `(path . \"Path\")' to `crate-detail-fields'."
  (declare (side-effect-free t))
  (crate-record-create
   :name (crate--json-value (gethash "name" package))
   :description (crate--json-value (gethash "description" package))
   :documentation (crate--json-value (gethash "documentation" package))
   :homepage (crate--json-value (gethash "homepage" package))
   :repository (crate--json-value (gethash "repository" package))
   :latest-version (crate--json-value (gethash "version" package))
   :license (crate--json-value (gethash "license" package))
   :path (directory-file-name (file-name-as-directory
                               (expand-file-name dir)))
   :dependencies
   (mapcar (lambda (dep) (crate-local--dependency-row dep dir))
           (gethash "dependencies" package))))

(defun crate-local--record (dir)
  "Return the crate record of the local crate in DIR, or nil."
  (let* ((dir (file-name-as-directory (expand-file-name dir)))
         (manifest (crate-local--manifest dir))
         (cached (with-memoization
                     (gethash (list 'local manifest) crate--data-cache)
                   (or (when-let* ((json (crate-local--metadata dir))
                                   (package (crate-local--package json manifest)))
                         (crate-record-from-cargo package dir))
                       :failed))))
    (unless (eq cached :failed)
      cached)))

(defun crate-local--forget (dir)
  "Drop the cached record of the local crate in DIR."
  (remhash (list 'local (crate-local--manifest dir)) crate--data-cache))


;;; Doc Build

(defcustom crate-doc-enable t
  "When non-nil, enable on-demand rustdoc builds via Nix.
Requires Nix and the nightly rustc toolchain, which the companion
crate-doc.nix fetches."
  :type 'boolean
  :group 'crate)

(defcustom crate-doc-nix-file nil
  "Path of the companion `crate-doc.nix' file.
nil means to look next to `crate.el' and in its `nix' directory.
The Nix package writes the store path of the file here, because the
installed package holds the Emacs Lisp files alone."
  :type '(choice (const :tag "Look next to crate.el" nil) file)
  :group 'crate)

(defvar crate-doc--cache (make-hash-table :test #'equal)
  "Cache mapping (crate name, database path) keys to parsed rustdoc JSON.
Memoized — cleared by `crate-refresh-cache'.")

(defvar crate-doc--status (make-hash-table :test #'equal)
  "Rustdoc build status keyed like `crate-doc--cache'.
`running' names a build that still runs and a string names the
reason that the crate has no rustdoc JSON.  A reader without a
module tree must learn what to fix, so every failed start stores a
reason here.")

(defun crate-doc--set-status (name status)
  "Set the rustdoc build status of crate NAME to STATUS.
A nil STATUS drops the entry."
  (if status
      (puthash (list name crate-data-path) status crate-doc--status)
    (remhash (list name crate-data-path) crate-doc--status)))

(defun crate-doc--status-of (name)
  "Return the rustdoc build status of crate NAME.
The answer is `running', a reason string, or nil when no build ran."
  (declare (side-effect-free t))
  (gethash (list name crate-data-path) crate-doc--status))

(defun crate-doc--unavailable-reason ()
  "Return the reason that no rustdoc build starts."
  (if (crate-doc--nix-path)
      "`nix-build' is not on `executable-find'"
    "`crate-doc.nix' is not next to `crate.el'"))

(defun crate-doc--companion-file (explicit names)
  "Return the companion Nix file that EXPLICIT names, or the first of NAMES.
NAMES holds paths relative to the directory of the installed
`crate.el', because a package that `melpaBuild' installs carries no
`nix' directory.  A nil EXPLICIT asks for a lookup."
  (or (and explicit (file-readable-p explicit) explicit)
      (when-let* ((lib (locate-library "crate"))
                  (dir (file-name-directory lib)))
        (seq-find #'file-exists-p
                  (mapcar (lambda (name) (expand-file-name name dir))
                          names)))))

(defun crate-doc--nix-path ()
  "Return the path of the companion crate-doc.nix file, or nil."
  (crate-doc--companion-file crate-doc-nix-file
                             '("crate-doc.nix" "nix/crate-doc.nix")))

(defvar crate-doc--in-flight (make-hash-table :test #'equal)
  "In-flight async doc builds keyed by crate name.")

(defvar crate-doc--waiters (make-hash-table :test #'equal)
  "Buffers that wait for the rustdoc build of a crate, keyed by name.
One build serves every buffer that shows the crate, and a buffer
joins the list when it asks mid-build, so a detail buffer must not
starve the tree of the same crate.")

(defun crate-doc--add-waiter (name buffer)
  "Wait for the build of crate NAME in BUFFER."
  (puthash name
           (cons buffer (delete buffer (gethash name crate-doc--waiters)))
           crate-doc--waiters))

(defvar crate-doc--render-function nil
  "Function that re-renders the buffer of a finished rustdoc build.
A tree buffer sets this buffer-locally.  nil means `crate--render',
the detail buffer.")

(defvar crate-doc--generation 0
  "Generation counter for async doc builds.
Bumped by `crate-refresh-cache'; results from older generations
are discarded.")

(defun crate-doc--json-from-build (out name)
  "Parse from `nix-build' output buffer OUT the rustdoc JSON of crate NAME.
The build documents the driver crate and every dependency of NAME,
so the document of NAME is the file that its canonical name names."
  (with-current-buffer out
    (goto-char (point-max))
    (forward-line -1)
    (let ((path (string-trim (buffer-substring (point) (point-max)))))
      (when (and path (not (string-empty-p path)) (file-exists-p path))
        (let ((json-file (expand-file-name
                          (concat (crate--canonical-name name) ".json")
                          (expand-file-name "share/doc" path))))
          (when (file-readable-p json-file)
            (with-temp-buffer
              (insert-file-contents json-file)
              (goto-char (point-min))
              (condition-case nil
                  (json-parse-buffer)
                (error nil)))))))))

(defun crate-doc--start-build (name)
  "Start an async rustdoc build for crate NAME.
Returns non-nil when a build is running, nil when unavailable: a
missing `nix-build', a missing crate-doc.nix or a spawn failure
caches the `:failed' sentinel, and the status names the reason, so
the buffer shows no module tree and explains the fix."
  (cond
   ;; Reuse the running build instead of spawning a second one.
   ((gethash name crate-doc--in-flight)
    (crate-doc--set-status name 'running)
    t)
   ((when-let* ((nix-path (crate-doc--nix-path))
                ((executable-find "nix-build")))
      (let ((gen crate-doc--generation)
            (path crate-data-path)
            (out (generate-new-buffer " *crate-doc-build*")))
        (condition-case nil
            (progn
              (make-process
               :name (format "crate-doc-build-%s" name)
               :buffer out
               ;; Without this flag `nix-build' writes `result' into
               ;; `default-directory', and a database tree starts in
               ;; the read-only vendor directory of the Nix store.
               :command (list "nix-build" nix-path "--no-out-link"
                              "--argstr" "crateName" name)
               :noquery t
               :sentinel
               (lambda (proc _event)
                 (when (memq (process-status proc) '(exit signal))
                   (unwind-protect
                       (let* ((exited (eq 0 (process-exit-status proc)))
                              (json (and exited
                                         (crate-doc--json-from-build out name)))
                              (reason (unless json
                                        (if exited
                                            "`nix-build' wrote no rustdoc JSON"
                                          "`nix-build' exited with an error"))))
                         (remhash name crate-doc--in-flight)
                         ;; Discard stale results (e.g. cache refresh
                         ;; mid-build) — the generation moved on.
                         (when (= gen crate-doc--generation)
                           (puthash (list name path) (or json :failed)
                                    crate-doc--cache)
                           (let ((crate-data-path path))
                             (crate-doc--set-status name reason))
                           ;; One build serves every buffer that shows
                           ;; the crate, and each names its own renderer.
                           (dolist (waiter (gethash name crate-doc--waiters))
                             (when (buffer-live-p waiter)
                               (with-current-buffer waiter
                                 (funcall (or crate-doc--render-function
                                              #'crate--render)))))
                           (remhash name crate-doc--waiters)
                           (when reason
                             (message "crate: rustdoc build failed for %s"
                                      name))))
                     (when (buffer-live-p out)
                       (kill-buffer out))))))
              (puthash name t crate-doc--in-flight)
              (crate-doc--set-status name 'running)
              t)
          (error
           ;; Spawn failure: degrade like missing Nix.
           (when (buffer-live-p out)
             (kill-buffer out))
           (puthash (list name path) :failed crate-doc--cache)
           (crate-doc--set-status name "the build cannot start")
           (remhash name crate-doc--waiters)
           nil)))))
   (t
    ;; Missing nix-build or crate-doc.nix: cache the negative and its
    ;; reason so renders don't re-probe; `crate-refresh-cache' clears
    ;; both.
    (crate-doc--set-status name (crate-doc--unavailable-reason))
    (puthash (list name crate-data-path) :failed crate-doc--cache)
    (remhash name crate-doc--waiters)
    nil)))

(defun crate-doc--json (name)
  "Return the parsed rustdoc JSON for crate NAME, or nil.
A first call starts an async build and answers nil.  The build
re-renders every buffer that waits for it when it completes.  A nil
answer leaves the reason in `crate-doc--status-of' for the caller to
show."
  (cond
   ((not crate-doc-enable)
    (crate-doc--set-status name "`crate-doc-enable' is nil")
    nil)
   ((not (crate--crate name)) nil)
   (t
    (let ((cached (gethash (list name crate-data-path) crate-doc--cache)))
      (cond
       ((eq cached :failed) nil)
       (cached cached)
       (t
        (crate-doc--add-waiter name (current-buffer))
        (crate-doc--start-build name)
        nil))))))

(defun crate-doc--forget (name)
  "Drop the cached rustdoc JSON and status of crate NAME."
  (let ((key (list name crate-data-path)))
    (remhash key crate-doc--cache)
    (remhash key crate-doc--status)))

(defun crate-doc--module-tree (json)
  "Return the module tree from rustdoc JSON.
Returns a nested list `((NAME KIND (CHILDREN...) DOC) ...)', where
KIND is a symbol such as `module' or `struct' and DOC is the first
sentence of the item's docstring, or nil."
  (declare (pure t) (side-effect-free t))
  (when-let* ((root-id (gethash "root" json))
              (index (gethash "index" json))
              (root-num (if (integerp root-id) root-id
                          (string-to-number root-id)))
              (root-str (number-to-string root-num))
              (root-item (gethash root-str index)))
    (cl-labels
        ((doc-summary (raw)
           (when (and raw (not (eq raw :null))
                      (not (string-empty-p raw)))
             (let ((s (string-replace "\n" " " raw)))
               (string-limit
                (or (when-let* ((dot (string-search ". " s)))
                      (substring s 0 (1+ dot)))
                    (when-let* ((hash (string-search " ##" s)))
                      (substring s 0 hash))
                    s)
                80))))
         (walk (id-str)
           (when-let* ((item (gethash id-str index)))
             (let* ((name (gethash "name" item))
                    (inner (gethash "inner" item))
                    (docs (doc-summary (gethash "docs" item)))
                    (kind (and inner
                               (let ((keys (hash-table-keys inner)))
                                 (when keys (intern (car keys))))))
                    (children
                     (when (and inner (eq kind 'module))
                       (when-let* ((mod (gethash "module" inner))
                                   (ids (gethash "items" mod)))
                         ;; `walk' returns nil for IDs missing from the
                         ;; index; drop them so callers never see nil
                         ;; entries.
                         (delq nil (mapcar (lambda (id)
                                             (walk (if (integerp id)
                                                       (number-to-string id)
                                                     (number-to-string (floor id)))))
                                           ids))))))
               (list name kind children docs)))))
      (delq nil (mapcar (lambda (id)
                          (walk (if (integerp id)
                                    (number-to-string id)
                                  (number-to-string (floor id)))))
                        (gethash "items" (gethash "module" (gethash "inner" root-item))))))))


;;; Helpers

(defun crate--description (&optional record)
  "Return the description of RECORD.
RECORD defaults to `crate-data'.  Truncates to `fill-column', and
answers an empty string when the description is missing or :null."
  (declare (side-effect-free t))
  (let ((record (or record crate-data)))
    (or (when-let* ((it (and record (crate-record-description record)))
                    ((not (eq it :null))))
          (setq it (string-replace "\n" "" it))
          (setq it (truncate-string-to-width it fill-column nil nil t))
          it)
        "")))

(defun crate--dependency-from-row (row)
  "Return a `crate-dependency' from a dependency database ROW."
  (declare (pure t) (side-effect-free t))
  (crate-dependency-create
   :name (nth 0 row)
   :req (nth 1 row)
   :kind (nth 2 row)
   :optional (nth 3 row)
   :source (nth 4 row)))

(defun crate--deps (name)
  "Return `crate-dependency' objects for crate NAME from SQLite."
  (when (and crate-data-path (file-exists-p crate-data-path))
    (let ((cached (with-memoization
                    (gethash (list 'deps crate-data-path name) crate--data-cache)
                    ;; Return :failed sentinel so with-memoization
                    ;; doesn't retry failed queries on every call.
                    (condition-case nil
                        (let ((db (sqlite-open crate-data-path)))
                          ;; `unwind-protect', never `prog1': a failed
                          ;; query must not leak the handle.
                          (unwind-protect
                              (mapcar #'crate--dependency-from-row
                                      (sqlite-select db
                                                     "SELECT dep_name, req, kind, optional
                                  FROM dependencies WHERE crate_name = ?
                                  ORDER BY optional, kind, dep_name"
                                                     (list name)))
                            (sqlite-close db)))
                      (error :failed)))))
      (unless (eq cached :failed)
        cached))))

(defconst crate--dependents-sql
  "SELECT DISTINCT crate_name FROM dependencies WHERE dep_name = ?
   ORDER BY crate_name")

(defun crate--dependents (name)
  "Return the names of crates depending on crate NAME.
A reverse lookup on the `dependencies' table, cut at
`crate-dependents-limit' rows."
  (car (crate--dependents-data name)))

(defun crate--dependents-truncated-p (name)
  "Return non-nil when `crate--dependents' cut the list for NAME."
  (cdr (crate--dependents-data name)))

(defun crate--dependents-data (name)
  "Return the (NAMES . TRUNCATED) pair that describes the dependents of NAME.
TRUNCATED is non-nil when more crates depend on NAME than NAMES
lists.  A crate that nothing depends on caches `(nil . nil)', which
survives the `or' of `with-memoization'."
  (when (and crate-data-path (file-exists-p crate-data-path))
    (let ((cached
           (with-memoization
               (gethash (list 'dependents crate-data-path name) crate--data-cache)
             (condition-case nil
                 (let* ((db (sqlite-open crate-data-path))
                        (limit (and crate-dependents-limit
                                    (1+ crate-dependents-limit)))
                        (rows
                         (unwind-protect
                             (mapcar #'car
                                     (if limit
                                         (sqlite-select
                                          db (concat crate--dependents-sql " LIMIT ?")
                                          (list name limit))
                                       (sqlite-select db crate--dependents-sql
                                                      (list name))))
                           (sqlite-close db))))
                   (if limit
                       (cons (seq-take rows crate-dependents-limit)
                             (> (length rows) crate-dependents-limit))
                     (cons rows nil)))
               (error :failed)))))
      (unless (eq cached :failed)
        cached))))

(defun crate--format-downloads (n)
  "Format N as a human-readable download count."
  (declare (pure t) (side-effect-free t))
  (cond
   ((>= n 1000000000) (format "%.1fB" (/ n 1000000000.0)))
   ((>= n 1000000) (format "%.1fM" (/ n 1000000.0)))
   ((>= n 1000) (format "%dK" (/ n 1000)))
   (t (number-to-string n))))

(defun crate--parse-time (stamp)
  "Return crates.io timestamp STAMP as an Emacs time value, or nil.
STAMP is the SQLite text of a `crates' table date field, for example
\"2026-06-27 22:26:12.785151+00\"."
  (when (stringp stamp)
    (condition-case nil
        (let* ((iso (replace-regexp-in-string " " "T" stamp t t))
               (iso (cond
                     ((string-match "\\([+-][0-9][0-9]\\)\\'" iso)
                      (concat iso ":00"))
                     ((string-match "\\([+-][0-9][0-9][0-9][0-9]\\)\\'" iso)
                      (let ((start (match-beginning 1)))
                        (concat (substring iso 0 (+ start 3))
                                ":" (substring iso (+ start 3)))))
                     (t iso)))
               (decoded (parse-time-string iso)))
          (when (cl-every #'identity (seq-take decoded 6))
            (encode-time decoded)))
      (error nil))))

(defun crate--date-value (stamp)
  "Return crates.io timestamp STAMP as a detail value."
  (if-let* ((time (crate--parse-time stamp)))
      (list-time-create :time time :face 'crate-date)
    (list-cell stamp 'crate-date)))

;;; Faces

(defface crate-name-face
  '((t :inherit (package-name bold)))
  "Face for the crate name."
  :group 'crate)

(defface crate-url
  '((t :inherit link))
  "Face for URLs."
  :group 'crate)

(defface crate-date
  '((t :inherit marginalia-date))
  "Face for update dates."
  :group 'crate)

(defface crate-id
  '((t :inherit marginalia-number))
  "Face for ID numbers."
  :group 'crate)

(defface crate-version
  '((t :inherit magit-tag))
  "Face for versions."
  :group 'crate)

(defface crate-license
  '((t :inherit (shadow)))
  "Face for licenses."
  :group 'crate)

(defface crate-description
  '((t :inherit (package-description default)))
  "Face for descriptions."
  :group 'crate)

;;; Typed values

(cl-defstruct (crate-link (:constructor crate-link-create))
  "Value that prints as a crate name and visits that crate.
NAME is the crate name, and LABEL is the printed text when it differs
from NAME, for example a duplicate dependency suffix."
  name
  label)

(cl-defmethod list-value-text ((value crate-link))
  "Return VALUE as a clickable crate name."
  (let* ((name (crate-link-name value))
         (text (copy-sequence (or (crate-link-label value) name))))
    (put-text-property 0 (length text) 'list-value value text)
    (put-text-property 0 (length text) 'face 'crate-url text)
    (put-text-property 0 (length text) 'mouse-face 'highlight text)
    (put-text-property 0 (length text) 'follow-link t text)
    (put-text-property 0 (length text) 'help-echo
                       (format "View crate: %s" name) text)
    text))

(cl-defmethod list-value-visit ((value crate-link))
  "Display the crate detail buffer of VALUE."
  (find-crate (crate-link-name value)))

(cl-defmethod list-value-things ((value crate-link))
  "Return VALUE as the crates.io URL of its crate."
  (list (cons 'url (concat crate--crates-io-url
                           (crate-link-name value)))))

;;; Detail maps

(cl-defstruct (crate-detail-row (:include list-row)
                                (:constructor crate-detail-row-create))
  "Row that supplies the detail map of one crate detail buffer.
RECORD is the `crate-record' that the buffer shows."
  record)

(defun crate--row-key (record)
  "Return the detail row key of crate RECORD."
  (list (crate--canonical-name (or (crate-record-name record) ""))
        (crate-record-path record)))

(cl-defmethod list-row-details ((row crate-detail-row))
  "Return the detail map of ROW."
  (crate--detail-map (crate-detail-row-record row)))

(defun crate--url-value (url)
  "Return URL as a typed URL value or as plain text.
A string with a URI scheme becomes a `url' record."
  (if (and (stringp url)
           (string-match-p "\\`[a-zA-Z][a-zA-Z0-9+.-]*:" url))
      (url-generic-parse-url url)
    url))

(defun crate--field-value (key record)
  "Return the detail value of field KEY for crate RECORD."
  (pcase key
    ('name
     (when-let* ((display (crate--json-value (crate-record-name record))))
       (list-cell display 'crate-name-face)))
    ('description
     (let ((desc (crate--description record)))
       (if (string-empty-p desc)
           ""
         (list-cell desc 'crate-description))))
    ('homepage
     (crate--url-value
      (crate--json-value (crate-record-homepage record))))
    ('repository
     (crate--url-value
      (crate--json-value (crate-record-repository record))))
    ('documentation
     (if-let* ((doc (crate--json-value (crate-record-documentation record))))
         (crate--url-value doc)
       (crate--url-value
        (format "https://docs.rs/%s"
                (downcase (string-replace
                           "_" "-"
                           (or (crate--json-value
                                (crate-record-name record))
                               "")))))))
    ('latest_version
     (when-let* ((version (crate--json-value
                          (crate-record-latest-version record))))
       (list-cell version 'crate-version)))
    ('license
     (when-let* ((license (crate--json-value
                           (crate-record-license record))))
       (list-cell license 'crate-license)))
    ('downloads
     (when-let* ((count (crate--json-value
                         (crate-record-downloads record))))
       (list-cell (crate--format-downloads count) 'crate-id)))
    ('created_at
     (when-let* ((date (crate--json-value
                        (crate-record-created-at record))))
       (crate--date-value date)))
    ('updated_at
     (when-let* ((date (crate--json-value
                        (crate-record-updated-at record))))
       (crate--date-value date)))
    ('path
     (when-let* ((path (crate--json-value (crate-record-path record))))
       (list-path-create :path path :kind 'directory)))
    (_ (crate-record-field record key))))

(defun crate--field-details (record)
  "Return the ordered field map of crate RECORD."
  (mapcar (lambda (field)
            (cons (cdr field)
                  (crate--field-value (car field) record)))
          crate-detail-fields))

(defun crate--repository-directory (repo)
  "Return the local checkout directory of REPO, or nil."
  (declare (side-effect-free t))
  (cond
   ((functionp crate-repository-directory)
    (funcall crate-repository-directory repo))
   ((stringp crate-repository-directory)
    (expand-file-name (string-replace "/" "__"
                                      (string-remove-prefix "https://" repo))
                      crate-repository-directory))))

(defun crate--set-default-directory (record)
  "Select the checkout of crate RECORD.
A local crate sets its own directory; a database crate sets its
local checkout when one exists, or the variable
`temporary-file-directory' otherwise."
  (if-let* ((local-path (crate-record-path record)))
      (setq-local default-directory (file-name-as-directory local-path))
    (setq-local default-directory
                (if-let* ((repo (crate-record-repository record))
                          ((stringp repo))
                          (dir (crate--repository-directory repo))
                          ((file-exists-p dir)))
                    (file-name-as-directory dir)
                  (file-name-as-directory temporary-file-directory)))))

(defun crate--dependencies-of (record)
  "Return the dependency objects of crate RECORD."
  (if (crate-record-path record)
      (crate-record-dependencies record)
    (crate--deps (crate--canonical-name
                  (or (crate-record-name record) "")))))

(defun crate--dependency-target (dep local)
  "Return the version or source column of `crate-dependency' DEP.
A LOCAL dependency comes from `cargo metadata', so a registry
dependency reads like a Cargo.toml line and a path or a git
dependency shows the table that names its origin."
  (declare (pure t) (side-effect-free t))
  (if-let* ((source (crate-dependency-source dep)))
      (format "{ %s = \"%s\" }" (car source) (cdr source))
    (let ((req (crate-dependency-req dep)))
      (if local
          (format "= \"%s\"" (string-remove-prefix "^" (or req "*")))
        (or req "")))))

(defun crate--dependency-note (dep)
  "Return the kind and optional note of `crate-dependency' DEP."
  (declare (pure t) (side-effect-free t))
  (concat (when-let* ((kind (crate-dependency-kind dep))
                      ((not (equal kind "normal"))))
            (format "  %s" kind))
          (when (memq (crate-dependency-optional dep) '(1 t))
            "  (optional)")))

(defun crate--dependency-details (deps local-path)
  "Return the detail map of `crate-dependency' objects DEPS.
LOCAL-PATH selects the local crate shape of the dependency targets."
  (let ((counts (make-hash-table :test #'equal))
        (used (make-hash-table :test #'equal))
        (entries nil))
    (dolist (dep deps (nreverse entries))
      (let* ((name (or (crate-dependency-name dep) "???"))
             (source (crate-dependency-source dep))
             (occurrence (1+ (gethash name counts 0)))
             (label (if (= occurrence 1)
                        name
                      (format "%s (%d)" name occurrence))))
        (while (gethash label used)
          (setq occurrence (1+ occurrence)
                label (format "%s (%d)" name occurrence)))
        (puthash name occurrence counts)
        (puthash label t used)
        (let ((key (if source
                       label
                     (list-value-text
                      (crate-link-create :name name :label label))))
              (value (concat (or (crate--dependency-target dep local-path) "")
                             (crate--dependency-note dep))))
          (push (cons key value) entries))))))

(defun crate--dependents-details (names truncated-p)
  "Return the detail map of dependent crate NAMES.
TRUNCATED-P adds a final line that says the list was cut."
  (append
   (mapcar (lambda (name)
             (cons (list-value-text (crate-link-create :name name)) nil))
           names)
   (when truncated-p
     (list (cons "…" "more dependents not shown")))))

(defun crate--module-label (item)
  "Return the printed label of module tree ITEM.
The label carries the kind tag and the doc summary with their faces."
  (let ((name (car item))
        (kind (cadr item))
        (docs (cadddr item)))
    (list-cell
     (if kind (format "[%s] " kind) "") 'crate-version
     (format "%s" name) nil
     (if docs (format " — %s" docs) "") 'crate-description)))

(defun crate--module-details (items)
  "Return the detail map of module tree ITEMS.
A module with children is a container section; a leaf is an item
with a nil value.  An item named `:null' is a use import and adds no
entry."
  (let ((counts (make-hash-table :test #'equal))
        (entries nil))
    (dolist (item items (nreverse entries))
      (unless (eq (car item) :null)
        (let* ((base (crate--module-label item))
               (count (1+ (gethash base counts 0)))
               (label (if (= count 1)
                          base
                        (concat base (format " (%d)" count))))
               (children (crate--module-details (caddr item))))
          (puthash base count counts)
          (push (cons label children) entries))))))

(defun crate--modules-details (record)
  "Return the Modules section map of crate RECORD, or nil.
A local crate shows no Modules section.  The map is nil when no
rustdoc build answered or runs for RECORD."
  (unless (crate-record-path record)
    (let* ((name (crate--canonical-name
                  (or (crate-record-name record) "")))
           (json (crate-doc--json name))
           (failed (gethash (list name crate-data-path) crate-doc--cache))
           (building (and crate-doc-enable
                          (gethash name crate-doc--in-flight))))
      (cond
       (json
        (or (crate--module-details (crate-doc--module-tree json))
            (make-hash-table :test #'equal)))
       (failed
        (let ((reason (crate-doc--status-of name)))
          (list (cons (if reason
                          (format "(rustdoc unavailable: %s)" reason)
                        "(rustdoc unavailable)")
                      nil))))
       (building
        (list (cons "(rustdoc build in progress…)" nil)))))))

(defun crate--structure-details ()
  "Return the Structure section map of the current crate."
  (list (cons (list-value-text
               (list-link-create
                :text "open the crate tree"
                :action #'crate-tree-show
                :help "Open the item structure table"))
              nil)))

(defun crate--detail-map (record)
  "Return the ordered detail map of crate RECORD."
  (let ((name (crate--canonical-name
               (or (crate-record-name record) ""))))
    (append
     (crate--field-details record)
     (when-let* ((deps (crate--dependencies-of record)))
       (list (cons "Dependencies"
                   (crate--dependency-details deps (crate-record-path record)))))
     (when-let* ((dependents (crate--dependents name)))
       (list (cons "Dependents"
                   (crate--dependents-details
                    dependents (crate--dependents-truncated-p name)))))
     (when-let* ((modules (crate--modules-details record)))
       (list (cons "Modules" modules)))
     (list (cons "Structure" (crate--structure-details))))))

;;; Major Mode

(defvar-keymap crate-mode-map
  :doc "Keymap for `crate-mode'."
  :parent list-detail-mode-map
  "w" #'crate-copy-dependency
  "S" #'crate-tree-show)

(define-derived-mode crate-mode list-detail-mode "Crate"
  "Major mode for displaying Rust crate details.

Do not invoke this mode directly.  Use `find-crate' for a crates.io
crate and `crate-visit-directory' for a local directory that holds
a `Cargo.toml'.  The buffer prints the detail map of its row through
`list-detail-mode', so fields align, sections fold, and typed values
open through `list-value-visit'."
  :interactive nil
  (setq-local magit-section-inhibit-markers t)
  (when crate-goto-address
    (goto-address-mode 1))
  (setq-local bookmark-make-record-function
              #'crate--bookmark-make-record-function)
  (setq-local revert-buffer-function #'crate--revert)
  (setq-local list-buffers-directory nil))

(defun crate--ensure-mode ()
  "Enter `crate-mode' unless the current buffer already uses it."
  (unless (derived-mode-p 'crate-mode)
    (crate-mode)))

(defun crate--revert (&optional _ignore-auto _noconfirm _preserve-modes)
  "Re-render the current crate buffer.
A local crate reads its `Cargo.toml' again first, so `g' shows an
edited description or dependency list."
  (when crate-local-path
    (crate-local--forget crate-local-path)
    (when-let* ((record (crate-local--record crate-local-path)))
      (setq-local crate-data record)))
  (crate--render))

(defun crate--render ()
  "Render the current crate detail buffer.
Erases existing content first, so re-rendering is idempotent.
Point and folds survive through `list-detail-render'."
  (when (and crate-data (not (crate--json-value (crate-record-name crate-data))))
    (let ((record (copy-crate-record crate-data)))
      (setf (crate-record-name record) crate-name)
      (setq-local crate-data record)))
  (crate--set-default-directory crate-data)
  (let ((row (crate-detail-row-create
              :key (crate--row-key crate-data)
              :record crate-data)))
    (setq-local list-detail-row row)
    (list-detail-render)
    (set-buffer-modified-p nil)))


;;; Completion

(defun crate--sql-like-escape (s)
  "Escape LIKE wildcards in S for use with ESCAPE '\\'.
Underscore and percent are valid crate-name characters, so they
must match literally."
  (declare (pure t) (side-effect-free t))
  (setq s (string-replace "\\" "\\\\" s))
  (setq s (string-replace "%" "\\%" s))
  (string-replace "_" "\\_" s))

(defconst crate--match-names-sql
  "SELECT name FROM crates WHERE name LIKE ? ESCAPE '\\' ORDER BY name")

(defun crate--match-names (prefix)
  "Return published crate names starting with PREFIX.
Queries SQLite per call, so no full name list materializes.

The connection turns on `case_sensitive_like'.  `LIKE' compares
case-insensitively by default, which keeps SQLite off the `name'
primary-key btree: `EXPLAIN QUERY PLAN' answers `SCAN crates', and
one keystroke costs 50 ms.  Stored names are all lowercase, so a
case-sensitive LIKE over a downcased PREFIX walks the btree
instead: 0.03 ms."
  (when (and crate-data-path (file-exists-p crate-data-path))
    (condition-case nil
        (let ((db (sqlite-open crate-data-path))
              (pattern (concat (crate--sql-like-escape (downcase prefix)) "%")))
          ;; `unwind-protect', never `prog1'.
          (unwind-protect
              (progn
                (sqlite-execute db "PRAGMA case_sensitive_like=ON")
                (mapcar #'car
                        (if crate-completion-limit
                            (sqlite-select db (concat crate--match-names-sql " LIMIT ?")
                                           (list pattern crate-completion-limit))
                          (sqlite-select db crate--match-names-sql (list pattern)))))
            (sqlite-close db)))
      (error nil))))

(defun crate--annotate (candidate)
  "Return the completion annotation for crate CANDIDATE."
  (let* ((data (crate--crate candidate))
         (desc (and data (crate-record-description data))))
    (when (and desc (not (eq desc :null))
               (not (string-empty-p desc)))
      (concat (propertize " " 'display '(space :align-to center))
              (string-limit (string-replace "\n" " " desc)
                            crate-annotation-width)))))

(defun crate-refresh-cache ()
  "Discard cached crate data."
  (interactive)
  (setq crate--data-cache (make-hash-table :test 'equal)
        crate-doc--cache (make-hash-table :test 'equal)
        crate-doc--status (make-hash-table :test 'equal)
        crate-doc--waiters (make-hash-table :test 'equal)
        crate-doc--in-flight (make-hash-table :test 'equal))
  ;; Discard results of builds started before the refresh.
  (incf crate-doc--generation)
  (message "crate: cache cleared"))


;;; Interactive Commands

(declare-function crate-tree "crate-tree" (name))
(declare-function crate-tree-directory "crate-tree" (directory))

(defun crate-tree-show ()
  "Show the item structure of the crate that the current buffer shows.
In `crate-browse-mode' the row at point names the crate, in
`crate-mode' the buffer does, and any other buffer prompts for a
crate name."
  (interactive)
  (require 'crate-tree)
  (cond
   ((derived-mode-p 'crate-browse-mode)
    (crate-tree (crate-browse--current-name)))
   ((derived-mode-p 'crate-mode)
    (if crate-local-path
        (crate-tree-directory crate-local-path)
      (crate-tree crate-name)))
   (t
    (call-interactively #'crate-tree))))

(defun crate--display-named (name)
  "Display details for the Rust crate NAME in `crate-mode'.
A crates.io URL loses its prefix and any trailing version path."
  (let ((cand name))
    ;; Strip crates.io URL prefix and any trailing version path.
    (when (string-prefix-p crate--crates-io-url cand)
      (setq cand (string-remove-prefix crate--crates-io-url cand))
      (when-let* ((slash (string-search "/" cand)))
        ;; Don't drop the version silently — surface it.
        (let ((version (substring cand (1+ slash))))
          (setq cand (substring cand 0 slash))
          (unless (string-empty-p version)
            (message "crate: requested version %s ignored (showing latest)"
                     version)))))
    (setq cand (crate--canonical-name cand))
    (let ((entry (crate--crate cand)))
      ;; No database at all: blame the configuration, not the name.
      (unless crate-data-path
        (user-error "No crate database configured — set `crate-data-path'"))
      (unless entry
        (if (crate--database-readable-p)
            (user-error "Crate `%s' not found" cand)
          (user-error "Crate database `%s' unreadable" crate-data-path)))
      (let ((bufname (format "Crate: %s" cand)))
        (crate--display-buffer bufname)
        (crate--ensure-mode)
        ;; Set the crate locals after the mode (whose
        ;; `kill-all-local-variables' would otherwise wipe them),
        ;; then render.  Re-rendering an existing buffer is safe:
        ;; `crate--render' erases first.
        (setq-local crate-name cand)
        (setq-local crate-data entry)
        (setq-local crate-local-path nil)
        (crate--render)
        (run-hooks 'crate-visit-hook)))))

(defvar crate-history nil
  "History of the crate name prompts.")

(defun crate--collection ()
  "Return the `list-collection' of Rust crates."
  (list-collection-create
   :name 'crate
   :category 'crate
   :history 'crate-history
   :search (lambda (input _context)
             (crate--match-names input))
   :label (lambda (row _context) row)
   :annotation (lambda (row _context) (crate--annotate row))
   :resolve (lambda (input _context) input)
   :visit (lambda (row _context) (crate--display-named row))
   :open (lambda (context)
           (funcall 'crate-browse--open-list context))))

;;;###autoload
(defun find-crate (&optional name)
  "Display details for the Rust crate NAME in `crate-mode'.
Interactively, prompt for a crate name with completion.  A
crates.io URL loses its prefix and any trailing version path."
  (interactive)
  (if name
      (crate--display-named name)
    (list-collection-display (crate--collection) "crate> ")))


(defun crate-local--read-directory ()
  "Read the directory of a local crate with completion.
The `file-directory-p' predicate keeps files out of the
candidates."
  (completing-read "Crate directory: "
                   #'completion-file-name-table
                   #'file-directory-p
                   t nil 'file-name-history
                   (expand-file-name default-directory)))

;;;###autoload
(defun crate-visit-directory (&optional dir)
  "Display the Rust crate in local directory DIR in `crate-mode'.
DIR defaults to `default-directory' and must hold a `Cargo.toml'.
A virtual workspace root holds no package, so the command prompts
for one member and shows that member from its own directory.
The buffer shows no Dependents and no Modules section for a crate
that the database does not hold."
  (interactive (list (crate-local--read-directory)))
  (let ((dir (file-name-as-directory
              (expand-file-name (or dir default-directory)))))
    (unless (file-exists-p (crate-local--manifest dir))
      (user-error "No Cargo.toml in `%s'" (directory-file-name dir)))
    (let ((crate-dir (crate-local--resolve-directory dir)))
      (unless crate-dir
        (user-error "Cannot read the crate metadata of `%s'"
                    (directory-file-name dir)))
      (let ((record (crate-local--record crate-dir)))
        (unless record
          (user-error "Cannot read the crate metadata of `%s'"
                      (directory-file-name crate-dir)))
        (let* ((name (crate--canonical-name (crate-record-name record)))
               (bufname (format "Crate: %s (%s)" name
                                (directory-file-name crate-dir))))
          (crate--display-buffer bufname)
          (crate--ensure-mode)
          ;; Set the crate locals after the mode, whose
          ;; `kill-all-local-variables' would otherwise wipe them.
          (setq-local crate-name name)
          (setq-local crate-data record)
          (setq-local crate-local-path (crate-record-path record))
          (crate--render)
          (run-hooks 'crate-visit-hook))))))


;;;###autoload
(defun crate-browse-url (url &rest _args)
  "Browse a Rust crate URL by dispatching to `find-crate'."
  (find-crate url))

;;;###autoload
(defun crate-install-browse-url-handler ()
  "Make `browse-url' open crates.io URLs with `find-crate'."
  (interactive)
  (with-eval-after-load 'browse-url
    (add-to-list 'browse-url-default-handlers
                 (cons (concat "^" (regexp-quote crate--crates-io-url))
                       'crate-browse-url))))

;;; Bookmarks

(defun crate--bookmark-make-record-function ()
  "Create a bookmark record for the current crate buffer.
A local crate records its directory, so the handler reopens that
checkout and not the published crate of the same name."
  (let ((label (if crate-local-path
                   (format "Rust Crate: %s (%s)" crate-name crate-local-path)
                 (concat "Rust Crate: " crate-name))))
    `(,label
      (handler . crate-bookmark-jump)
      (crate . ,crate-name)
      (directory . ,crate-local-path)
      ;; This location tag is used as a description in the bookmark menu list
      (location . ,(crate--description)))))


;;;###autoload
(defun crate-bookmark-jump (bm)
  "Restore a crate bookmark BM.
A record with a directory goes to `crate-visit-directory' and
every other record to `find-crate'."
  (interactive (list (read-from-minibuffer "Bookmark: ")))
  (let ((dir (bookmark-prop-get bm 'directory)))
    (if dir
        (crate-visit-directory dir)
      (find-crate (bookmark-prop-get bm 'crate)))))
(put 'crate-bookmark-jump 'bookmark-handler-type "Crate")

;;; Org Integration

(with-eval-after-load 'org
  (require 'ol-crate))

;;; Evil Integration

;; The layer lives in its own file, so a user who has no evil loads no
;; evil code.  A user who loads evil after crate.el gets the layer at
;; that moment, and `crate-evil-auto-enable' decides whether the layer
;; enables itself.
(declare-function crate-evil-auto-setup "evil-crate" ())

(with-eval-after-load 'evil
  (require 'evil-crate)
  (crate-evil-auto-setup))


;;; Browse Mode

(defvar-keymap crate-browse-export-map
  :doc "Export keymap for `crate-browse-mode'."
  "c" #'crate-browse-export-cargo
  "m" #'crate-browse-export-markdown)

(defconst crate-browse--mouse-help
  "mouse-2: open in another window, mouse-3: menu")

(defun crate-browse--columns ()
  "Return the column vector of `crate-browse-mode'."
  (vector (list "Crate" 40 t
                :min-width crate-browse-name-min-width)
          (list "Version" (string-width "Version")
                'crate-browse--version-lessp)
          (list "Description" 0 nil
                :min-width crate-browse-description-min-width)))

(cl-defstruct (crate-browse-row (:include list-row)
                                (:constructor crate-browse-row--create))
  "Row of one crate in the browse table.
NAME is the published crate name, RECORD the `crate-record', and
CELLS the printed cells."
  name
  record
  cells)

(cl-defmethod list-row-cells ((row crate-browse-row) _columns)
  "Return the cells of ROW."
  (crate-browse-row-cells row))

(cl-defmethod list-row-visit ((row crate-browse-row))
  "Display the detail buffer of ROW."
  (find-crate (crate-browse-row-name row)))

(cl-defmethod list-row-help-echo ((_row crate-browse-row))
  "Return the mouse help of a browse row."
  crate-browse--mouse-help)

(cl-defmethod list-row-mouse-face ((_row crate-browse-row))
  "Highlight the name cell of a browse row."
  'highlight)

(defvar-keymap crate-browse-mode-map
  :doc "Keymap for `crate-browse-mode'."
  :parent list-mode-map
  "RET" #'crate-browse-visit
  "d" #'crate-browse-visit
  "C-c C-o" #'browse-url-at-point
  "o"   #'crate-browse-open-other-window
  "<mouse-2>" #'crate-browse-open-other-window-mouse
  "TAB" #'ignore
  "<double-mouse-1>" #'ignore
  "b"   #'crate-browse-search-url
  "w"   #'crate-copy-dependency
  "S"   #'crate-tree-show
  "e"   crate-browse-export-map)

(define-derived-mode crate-browse-mode list-mode "Crate-Browse"
  "Major mode for browsing Rust crates in a sortable table.

The table derives from `list-mode', so the columns fit the window,
a header click sorts, and `{` and `}` resize a column."
  :interactive nil
  (setq-local list-mode-columns (crate-browse--columns))
  (setq-local list-mode-default-sort-key '("Crate" . nil))
  (setq-local list-mode-refresh-function #'crate-browse--reload)
  (list-mode-init)
  (hl-line-mode 1)
  ;; Make any cell of a row detectable as the crates.io URL of the
  ;; crate, so `browse-url-at-point' follows the row of point.
  (setq-local thing-at-point-provider-alist
              (cons '(url . crate-browse--thing-at-point-url)
                    thing-at-point-provider-alist))
  ;; The crate evil layer owns the browse keys; keep the generic list
  ;; layer out of this table.
  (setq-local list-mode-evil-auto-enable nil)
  (when (bound-and-true-p list-mode-evil-mode)
    (list-mode-evil-mode -1))
  (when (boundp 'context-menu-functions)
    (remove-hook 'context-menu-functions #'list-mode-context-menu t)
    (add-hook 'context-menu-functions #'crate-browse--context-menu nil t))
  (setq-local bookmark-make-record-function
              #'crate-browse--bookmark-make-record))

(defvar-local crate-browse--name-list nil
  "Buffer-local list of crate names that the browse buffer is filtered to.")
(put 'crate-browse--name-list 'permanent-local t)

(defvar-local crate-browse--name-prefix nil
  "Buffer-local search term used for naming the browse buffer.")
(put 'crate-browse--name-prefix 'permanent-local t)

(defconst crate--version-re
  "\\`\\([0-9]+\\)\\(?:\\.\\([0-9]+\\)\\)?\\(?:\\.\\([0-9]+\\)\\)?\\(?:-\\([^+]+\\)\\)?\\(?:\\+.*\\)?\\'"
  "Regexp that splits a version string into its numeric and pre-release parts.
The minor and patch groups are optional, because a few old crates
publish a two-segment version such as \"0.1\".")

(defun crate--version-parts (version)
  "Return VERSION as (MAJOR MINOR PATCH PRE), or nil if it is no semver.
A missing segment counts as 0, so \"0.1\" reads as 0.1.0.  PRE is
nil for a release, or a list of pre-release identifiers.  Build
metadata after a plus sign does not affect precedence, so it is
dropped."
  (declare (pure t) (side-effect-free t))
  (when (and (stringp version)
             (string-match crate--version-re version))
    (list (string-to-number (match-string 1 version))
          (string-to-number (or (match-string 2 version) "0"))
          (string-to-number (or (match-string 3 version) "0"))
          (when-let* ((pre (match-string 4 version)))
            (mapcar (lambda (identifier)
                      (if (string-match-p "\\`[0-9]+\\'" identifier)
                          (string-to-number identifier)
                        identifier))
                    (split-string pre "\\."))))))

(defun crate--semver-identifier-lessp (a b)
  "Return non-nil when pre-release identifier A sorts before B.
A numeric identifier sorts before an alphanumeric one."
  (declare (pure t) (side-effect-free t))
  (cond ((and (integerp a) (integerp b)) (< a b))
        ((integerp a) t)
        ((integerp b) nil)
        (t (string< a b))))

(defun crate--semver-pre-lessp (a b)
  "Return non-nil when pre-release list A sorts before list B.
A list that prefixes a longer list sorts first, so \"alpha\" comes
before \"alpha.1\"."
  (declare (pure t) (side-effect-free t))
  (cond ((null a) t)
        ((null b) nil)
        ((equal (car a) (car b))
         (crate--semver-pre-lessp (cdr a) (cdr b)))
        (t (crate--semver-identifier-lessp (car a) (car b)))))

(defun crate--version-lessp (a b)
  "Return non-nil when version string A sorts before version string B.
Compare as semver, so \"1.9.0\" sorts before \"1.10.0\" and
\"1.0.0-rc.1\" before \"1.0.0\".  A value that is no semver falls
back to `string<', and an empty value sorts last."
  (declare (pure t) (side-effect-free t))
  (let ((a-parts (crate--version-parts a))
        (b-parts (crate--version-parts b)))
    (cond ((and a-parts b-parts)
           (let ((a-core (butlast a-parts))
                 (b-core (butlast b-parts))
                 (a-pre (nth 3 a-parts))
                 (b-pre (nth 3 b-parts)))
             (cond ((version-list-< a-core b-core) t)
                   ((version-list-< b-core a-core) nil)
                   ;; A release sorts after a pre-release of the
                   ;; same core version.
                   ((null a-pre) nil)
                   ((null b-pre) t)
                   (t (crate--semver-pre-lessp a-pre b-pre)))))
          ((string-empty-p (or a "")) nil)
          ((string-empty-p (or b "")) t)
          (t (string< a b)))))

(defun crate-browse--cell-text (cell)
  "Return table CELL as a string.
A cell holds a string or a cons of a label and button properties."
  (declare (pure t) (side-effect-free t))
  (cond ((stringp cell) cell)
        ((consp cell) (format "%s" (car cell)))
        (t "")))

(defun crate-browse--row-version (row)
  "Return the version of browse ROW, or an empty string."
  (declare (side-effect-free t))
  (let ((version (crate-record-latest-version
                  (crate-browse-row-record row))))
    (if (and (stringp version) (not (string-empty-p version)))
        version
      "")))

(defun crate-browse--version-lessp (a b)
  "Return non-nil when browse row A sorts before B by version.
The Version column compares semvers rather than the strings it
prints."
  (declare (side-effect-free t))
  (crate--version-lessp (crate-browse--row-version a)
                        (crate-browse--row-version b)))

(defun crate-browse--entry (record &optional name)
  "Return a browse row for crate RECORD.
NAME is the row name when RECORD carries none."
  (declare (side-effect-free t))
  (let* ((name (or (crate-record-name record) name ""))
         (desc (crate-record-description record))
         (version (crate-record-latest-version record))
         (version-text (if (and (stringp version)
                                (not (string-empty-p version)))
                           (string-limit version
                                         crate-browse-version-max-width)
                         ""))
         (desc-text (if (and desc (not (eq desc :null)))
                        (string-limit (string-replace "\n" " " desc)
                                      crate-annotation-width)
                      "")))
    (crate-browse-row--create
     :key name
     :name name
     :record record
     :cells (vector (list-cell name 'crate-name-face)
                    (list-cell version-text 'crate-version)
                    (list-cell desc-text 'crate-description)))))

(defun crate-browse--entry-less (a b)
  "Return non-nil if browse row A sorts before B by name."
  (declare (side-effect-free t))
  (string< (crate-browse-row-name a)
           (crate-browse-row-name b)))

(defun crate-browse--entries (&optional name-list)
  "Generate the browse rows for all crates.
When NAME-LIST is non-nil, only include rows whose names appear in
the list.  The rows are sorted by name, because hash iteration order
is not."
  (let ((items (crate--list))
        rows)
    (when items
      (if name-list
          (dolist (name name-list (sort rows #'crate-browse--entry-less))
            (let ((record (or (gethash name items)
                             (gethash (crate--canonical-name name) items))))
              (when record
                (push (crate-browse--entry record name) rows))))
        (maphash (lambda (key record)
                   (push (crate-browse--entry record key) rows))
                 items)
        (sort rows #'crate-browse--entry-less)))))

(defun crate-browse--current-name ()
  "Return the crate name at point, or signal an error."
  (or (list-mode-key-at-point)
      (user-error "No crate on this line")))

(defun crate-browse--thing-at-point-url ()
  "Return the crates.io URL of the table row at point.
Serves as a `thing-at-point-provider-alist' entry for
`crate-browse-mode'."
  (declare (side-effect-free t))
  (when-let* ((name (list-mode-key-at-point)))
    (concat crate--crates-io-url name)))

;;; Mouse and context menu

(defun crate-browse--context-command (position buffer function)
  "Return a command that moves point to POSITION in BUFFER, then calls FUNCTION.
A context menu click leaves point alone, and the menu command can
run in another buffer."
  (lambda ()
    (interactive)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when (integer-or-marker-p position)
          (goto-char (min position (point-max))))
        (funcall function)))))

(defun crate-browse--context-menu (menu click)
  "Fill MENU with the table commands for the row under CLICK.
A click below the last row adds nothing."
  (let* ((position (posn-point (event-start click)))
         (buffer (current-buffer))
         (name (crate-browse--name-at-event click)))
    (when (and name (derived-mode-p 'crate-browse-mode))
      (let ((command (lambda (function)
                       (crate-browse--context-command position buffer
                                                     function))))
        (define-key-after menu [crate-browse-open]
          (list 'menu-item "Open Details"
                (funcall command
                         (lambda ()
                           (crate-browse--display name nil)))))
        (define-key-after menu [crate-browse-open-other-window]
          (list 'menu-item "Open in Other Window"
                (funcall command
                         (lambda ()
                           (crate-browse--display
                            name crate--other-window-action)))))
        (define-key-after menu [crate-browse-copy-dependency]
          (list 'menu-item "Copy Dependency Line"
                (funcall command (lambda () (crate-copy-dependency name)))))
        (define-key-after menu [crate-browse-export-cargo]
          (list 'menu-item "Export as Cargo.toml"
                #'crate-browse-export-cargo))
        (define-key-after menu [crate-browse-export-markdown]
          (list 'menu-item "Export as Markdown"
                #'crate-browse-export-markdown))
        (define-key-after menu [crate-browse-search-url]
          (list 'menu-item "Open on crates.io"
                (funcall command
                         (lambda ()
                           (browse-url (concat crate--crates-io-url name))))))
        (define-key-after menu [crate-browse-refresh-separator]
          menu-bar-separator)
        (define-key-after menu [crate-browse-revert]
          '(menu-item "Refresh" revert-buffer))))
    menu))

(defun crate-browse-visit ()
  "Display details for the crate at point."
  (declare (modes crate-browse-mode))
  (interactive)
  (find-crate (crate-browse--current-name)))

(defun crate-browse-search-url ()
  "Open the current crate on crates.io."
  (declare (modes crate-browse-mode))
  (interactive)
  (browse-url (concat crate--crates-io-url
                      (crate-browse--current-name))))

(defun crate-browse--display (name action)
  "Display the detail buffer of crate NAME with display ACTION."
  (unless (derived-mode-p 'crate-browse-mode)
    (user-error "Not a crate table buffer"))
  (unless name
    (user-error "No crate on this line"))
  (let ((crate-display-buffer-action action))
    (find-crate name)))

(defun crate-browse-open-other-window ()
  "Open the crate at point in another window."
  (declare (modes crate-browse-mode))
  (interactive)
  (crate-browse--display (list-mode-key-at-point)
                        crate--other-window-action))

(defun crate-browse--name-at-event (event)
  "Return the crate name of the table row under mouse click EVENT."
  (let* ((start (event-start event))
         (window (posn-window start))
         (position (posn-point start)))
    (when (and (windowp window) (integer-or-marker-p position))
      (with-current-buffer (window-buffer window)
        (save-excursion
          (goto-char (min position (point-max)))
          (list-mode-key-at-point))))))

(defun crate-browse-open-other-window-mouse (event)
  "Open the table row under mouse click EVENT in another window."
  (declare (modes crate-browse-mode))
  (interactive "e")
  (let* ((start (event-start event))
         (window (posn-window start)))
    (unless (windowp window)
      (user-error "No crate under the mouse"))
    (with-current-buffer (window-buffer window)
      (crate-browse--display (crate-browse--name-at-event event)
                            crate--other-window-action))))

;;; Export

(defun crate-browse--rows ()
  "Return the printed browse rows in display order."
  (mapcar #'car (list-mode-visible-rows)))

(defun crate-browse--row-export-cells (row)
  "Return the cells of ROW for export, with the full Version text."
  (let ((cells (copy-sequence (crate-browse-row-cells row))))
    (aset cells 1 (list-cell (crate-browse--row-version row) 'crate-version))
    cells))

(defun crate-browse--export-cell (cell)
  "Return table CELL as plain text on one line.
The face of a cell goes away with the properties."
  (declare (pure t) (side-effect-free t))
  (string-trim
   (replace-regexp-in-string
    "[ \t\n\r]+" " "
    (substring-no-properties (crate-browse--cell-text cell)))))

(defun crate-browse--export-markdown (rows)
  "Return ROWS as a Markdown table.
The header names the columns of `list-mode-columns'."
  (declare (side-effect-free t))
  (let* ((labels (mapcar (lambda (column) (car column))
                         (append list-mode-columns nil)))
         (line (lambda (cells)
                 (concat "| "
                         (mapconcat (lambda (text)
                                      (string-replace "|" "\\|" text))
                                    cells " | ")
                         " |")))
         (header (funcall line labels))
         (separator (concat "|"
                            (mapconcat (lambda (_label) " --- |")
                                       labels "")))
         (body '()))
    (dolist (row rows)
      (push (funcall line
                     (mapcar #'crate-browse--export-cell
                             (append (crate-browse--row-export-cells row)
                                     nil)))
            body))
    (concat (mapconcat #'identity
                       (cons header (cons separator (nreverse body)))
                       "\n")
            "\n")))

(defun crate-browse--export-cargo (rows)
  "Return ROWS as `Cargo.toml' dependency lines."
  (declare (pure t) (side-effect-free t))
  (if (null rows)
      ""
    (concat (mapconcat (lambda (row)
                         (crate--dependency-line
                          (crate-browse-row-name row)
                          (crate-browse--row-version row)))
                       rows "\n")
            "\n")))

(defun crate-browse--export-buffer (label text)
  "Show the export LABEL with TEXT in a read-only buffer."
  (let ((buffer (get-buffer-create (format "*Crates export: %s*" label))))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert text)
        (goto-char (point-min))
        (special-mode)
        (set-buffer-modified-p nil)))
    (crate--display-buffer buffer)))

(defun crate-browse-export-cargo ()
  "Export the visible table rows as `Cargo.toml' dependency lines.
The export follows the current sort and the filter."
  (declare (modes crate-browse-mode))
  (interactive)
  (unless (derived-mode-p 'crate-browse-mode)
    (user-error "Not a crate table buffer"))
  (crate-browse--export-buffer "Cargo.toml"
                              (crate-browse--export-cargo
                               (crate-browse--rows))))

(defun crate-browse-export-markdown ()
  "Export the visible table rows to a read-only Markdown buffer.
The export follows the current sort and the filter."
  (declare (modes crate-browse-mode))
  (interactive)
  (unless (derived-mode-p 'crate-browse-mode)
    (user-error "Not a crate table buffer"))
  (crate-browse--export-buffer "markdown"
                              (crate-browse--export-markdown
                               (crate-browse--rows))))

(defun crate-browse--reload ()
  "Rebuild the table rows from the buffer-local filter.
The refresh function of a browse buffer calls this, so
`revert-buffer' (`g') keeps the filter."
  (list-mode-set-rows (crate-browse--entries crate-browse--name-list)))

(defun crate-browse--refit-p ()
  "Return non-nil when the current crate table may refit on a resize."
  (declare (side-effect-free t))
  (or (null crate-browse-refit-max-entries)
      (<= (length list-mode-rows) crate-browse-refit-max-entries)))

(defun crate-browse--skip-resize-reprint (window)
  "Return non-nil when WINDOW shows a large crate table."
  (with-current-buffer (window-buffer window)
    (and (derived-mode-p 'crate-browse-mode)
         (not (crate-browse--refit-p)))))

(defun crate-browse--window-size-changed (original frame)
  "Call ORIGINAL on FRAME, skipping large crate tables.
ORIGINAL is the advised `list-mode--window-size-changed'."
  (let ((windows (window-list frame 'no-minibuffer)))
    (cl-letf (((symbol-function 'window-list)
               (lambda (&rest _)
                 (cl-remove-if #'crate-browse--skip-resize-reprint windows))))
      (funcall original frame))))

(advice-add 'list-mode--window-size-changed :around
            #'crate-browse--window-size-changed)

(defun crate--filter-by-name (name-prefix)
  "Return a list of crate names from the live cache matching NAME-PREFIX.
NAME-PREFIX matches as a substring (not a prefix)."
  (let ((names nil)
        (items (crate--list)))
    (when items
      (maphash (lambda (_key record)
                 (let ((name (crate-record-name record)))
                   (when (and name
                              (string-match-p (regexp-quote name-prefix) name))
                     (push name names))))
               items)
      (nreverse names))))

(defun crate-browse--bookmark-make-record ()
  "Create a bookmark record for the current browse buffer."
  `(,(format "Crates: %s"
             (or crate-browse--name-prefix "all"))
    (name-prefix . ,crate-browse--name-prefix)
    (sort-key . ,(list-mode-sort-key))
    (width-deltas . ,(copy-alist list-mode--width-deltas))
    (handler . crate-browse--bookmark-jump)))

(defun crate-browse--restore-state (bookmark)
  "Restore the sort key and column deltas that BOOKMARK holds.
A sort key that names no sortable column and a delta list that does
not match the table are ignored, so an old bookmark still opens."
  (when (derived-mode-p 'crate-browse-mode)
    (let* ((columns (append list-mode-columns nil))
           (sort-key (alist-get 'sort-key bookmark))
           (deltas (alist-get 'width-deltas bookmark))
           (changed nil))
      (when (and (consp sort-key)
                 (let ((column (assoc (car sort-key) columns)))
                   (and column (nth 2 column))))
        (let ((wanted (cons (car sort-key) (and (cdr sort-key) t))))
          (unless (equal list-mode--sort-key wanted)
            (setq-local list-mode--sort-key wanted)
            (setq changed t))))
      (when (and (consp deltas)
                 (cl-every (lambda (entry)
                             (and (consp entry)
                                  (integerp (cdr entry))
                                  (assoc (car entry) columns)))
                           deltas))
        (unless (equal list-mode--width-deltas deltas)
          (setq-local list-mode--width-deltas (copy-alist deltas))
          (setq changed t)))
      (when changed
        (list-mode-reprint)))))

(defun crate-browse--bookmark-jump (bookmark)
  "Restore a crate browse BOOKMARK.
The filtered name-list is re-derived from the live cache."
  (let ((name-prefix (bookmark-prop-get bookmark 'name-prefix))
        name-list)
    (when name-prefix
      (setq name-list (crate--filter-by-name name-prefix)))
    (crate-browse-crates name-list name-prefix)
    (crate-browse--restore-state bookmark)))

(defun crate-browse--open-list (context)
  "Display the crate table for CONTEXT.
CONTEXT is a plist with :name-list and :name-prefix."
  (let ((name-list (plist-get context :name-list))
        (name-prefix (plist-get context :name-prefix)))
    (let* ((buf-name (if name-prefix
                         (format "*Crates: %s*" name-prefix)
                       "*Crates*"))
           (buf (get-buffer-create buf-name)))
      (with-current-buffer buf
        (crate-browse-mode)
        (setq-local crate-browse--name-list name-list)
        (setq-local crate-browse--name-prefix name-prefix))
      (switch-to-buffer buf)
      (with-current-buffer buf
        (crate-browse--reload))
      buf)))

;;;###autoload
(defun crate-browse-crates (&optional name-list name-prefix)
  "Display Rust crates in a browseable table.
NAME-LIST restricts the table to the listed crates.  NAME-PREFIX
names the buffer \"*Crates: serde*\", so several searches coexist
in separate buffers."
  (interactive)
  (list-collection-display-list
   (crate--collection)
   (list :name-list name-list :name-prefix name-prefix)))


;;; Dependency Copy

(defun crate--dependency-line (name version)
  "Return a `Cargo.toml' dependency line for crate NAME at VERSION.
A nil, `:null' or empty VERSION becomes \"*\"."
  (declare (pure t) (side-effect-free t))
  (format "%s = \"%s\"" name
          (if (and (stringp version) (not (string-empty-p version)))
              version
            "*")))

(defun crate-copy-dependency (&optional name)
  "Copy a Cargo.toml dependency line for crate NAME to the `kill-ring'.
The line has the form NAME = \"VERSION\" and falls back to \"*\" when
the version is unknown.  Interactively, NAME is the current crate
in `crate-mode' or the entry at point in `crate-browse-mode'."
  (declare (modes crate-mode crate-browse-mode))
  (interactive)
  (let* ((name (or name
                   (cond
                    ((derived-mode-p 'crate-mode) crate-name)
                    ((derived-mode-p 'crate-browse-mode)
                     (crate-browse--current-name))
                    (t (user-error "No crate to copy")))))
         (data (or (and crate-name (string= name crate-name) crate-data)
                   (crate--crate name)))
         (version (and data (crate-record-latest-version data)))
         (line (crate--dependency-line
                (or (and data (crate-record-name data)) name)
                version)))
    (kill-new line)
    (message "Copied: %s" line)))


;;; Cargo.toml Integration

(defcustom crate-cargo-toml-modes '(toml-mode toml-ts-mode)
  "Major modes treated as `Cargo.toml' for crate-name completion.
crate.el never hard-requires a TOML mode."
  :type '(repeat symbol)
  :group 'crate)

(defun crate--cargo-in-dependencies-p ()
  "Return non-nil if point is inside a dependency section.
Recognizes the flat `[dependencies]', `[dev-dependencies]' and
`[build-dependencies]' headers, and excludes dotted tables, where
the crate name is already written."
  (save-excursion
    (when (re-search-backward "^\\[\\([^]]+\\)\\][[:space:]]*$" nil t)
      (member (match-string 1)
              '("dependencies" "dev-dependencies" "build-dependencies")))))

(defun crate-cargo-completion-at-point ()
  "Complete a crate name at point inside Cargo.toml dependency sections."
  (when (and (memq major-mode crate-cargo-toml-modes)
             (crate--cargo-in-dependencies-p))
    (let ((end (point)) start)
      (save-excursion
        (skip-chars-backward "a-zA-Z0-9_.-")
        (setq start (point)))
      (when (< start end)
        (list start end
              (list-collection-completion-table (crate--collection)))))))

;;;###autoload
(defun crate-install-cargo-toml-capf ()
  "Enable crate-name completion in `Cargo.toml' dependency sections.
The function stays silent outside TOML modes and dependency
sections."
  (interactive)
  (add-hook 'completion-at-point-functions
            #'crate-cargo-completion-at-point))


;;; Embark

(defvar embark-exporters-alist)
(defvar embark-keymap-alist)
(defvar embark-general-map)
(defvar embark-target-finders)

(defun crate--embark-export (candidates)
  "Export crate CANDIDATES for Embark.
The minibuffer search term becomes the name-prefix, so a bookmark
can re-derive the results."
  (let ((name-prefix (when (minibufferp)
                       (let ((s (minibuffer-contents)))
                         (and (not (string-empty-p s)) s)))))
    (crate-browse-crates candidates name-prefix)))

(defun crate--embark-browse-url (cand)
  "Open CAND on crates.io."
  (browse-url (concat crate--crates-io-url cand)))

(defun crate--property-bounds (property)
  "Return the bounds of PROPERTY around point, or nil.
The bounds cover the text that carries PROPERTY, the way Embark finds
the extent of a `shr-url'."
  (when (get-text-property (point) property)
    (cons (previous-single-property-change
           (min (1+ (point)) (point-max)) property nil (point-min))
          (next-single-property-change (point) property nil (point-max)))))

(defun crate--embark-target-value (thing kind)
  "Return an Embark target of THING with KIND from the value at point.
THING is a key of `list-value-things', such as `url' or `filename',
and KIND is the Embark target type, such as `url' or `file'."
  (when-let* ((value (list-value-at-point))
              (target (cdr (assq thing (list-value-things value))))
              (bounds (crate--property-bounds 'list-value)))
    (cons kind (cons target bounds))))

(defun crate--embark-target-url-at-point ()
  "Target the real URL of the typed value at point."
  (crate--embark-target-value 'url 'url))

(defun crate--embark-target-file-at-point ()
  "Target the real path of the typed value at point."
  (crate--embark-target-value 'filename 'file))

(with-eval-after-load 'embark
  (defvar-keymap crate-embark-map
    :doc "Embark actions for crate candidates."
    :parent embark-general-map
    "RET" #'find-crate
    "b"   #'crate--embark-browse-url
    "w"   #'crate-copy-dependency
    "i"   #'insert)
  (add-to-list 'embark-exporters-alist
               '(crate . crate--embark-export))
  (add-to-list 'embark-keymap-alist
               '(crate . crate-embark-map))
  ;; `add-hook' prepends, so the finders run before the builtin ones.
  (add-hook 'embark-target-finders #'crate--embark-target-file-at-point)
  (add-hook 'embark-target-finders #'crate--embark-target-url-at-point))

(provide 'crate)
;;; crate.el ends here
