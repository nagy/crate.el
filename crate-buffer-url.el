;;; crate-buffer-url.el --- Buffer URL for crate -*- lexical-binding: t; -*-

;; Copyright (C) 2025-2026  Daniel Nagy

;; This file is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as
;; published by the Free Software Foundation, either version 3 of the
;; License, or (at your option) any later version.

;; This file is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU Affero General Public License for more details.

;; You should have received a copy of the GNU Affero General Public License
;; along with this file.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Optional buffer-url integration.  Load this file to let a crate
;; detail buffer report its crates.io page:
;;
;;   (require 'crate-buffer-url)
;;
;; `buffer-url-get' and the commands built on it then answer the
;; crates.io URL of `crate-mode'.  A local crate answers nil, and so do
;; the browse and tree buffers.
;;
;; Each detail buffer installs the provider in its own hook value, so a
;; local crate answers nil and never falls through to the builtin
;; git-remote provider, which would answer the URL of the repository
;; that holds the checkout.  The file stays out of `crate.el' unless
;; the user loads it.

;;; Code:

(require 'buffer-url)
(require 'crate)

(defun crate-buffer-url--provider ()
  "Return the crates.io URL of the current crate detail buffer, or nil.
Return nil outside `crate-mode' and for a local crate."
  (when (and (derived-mode-p 'crate-mode)
             crate-name
             (not crate-local-path))
    (concat crate--crates-io-url crate-name)))

(defun crate-buffer-url--install ()
  "Install the URL provider in the current crate detail buffer.
The buffer-local value holds the provider alone, so a nil answer
stays nil and never falls through to the builtin git-remote provider."
  (setq-local buffer-url-provider-functions
              (list #'crate-buffer-url--provider)))

(defun crate-buffer-url--install-all ()
  "Install the URL provider in every open crate detail buffer."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (derived-mode-p 'crate-mode)
        (crate-buffer-url--install)))))

(add-hook 'crate-mode-hook #'crate-buffer-url--install)
(crate-buffer-url--install-all)
;; A buffer that a user opened before this layer loaded may hold the
;; git-remote answer in the cache.
(buffer-url-clear-cache)

(provide 'crate-buffer-url)

;;; crate-buffer-url.el ends here
