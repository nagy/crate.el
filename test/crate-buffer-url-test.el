;;; crate-buffer-url-test.el --- Tests for crate-buffer-url -*- lexical-binding: t; -*-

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

;; Tests of crate-buffer-url.el.  buffer-url is a build-time test
;; dependency, not a package dependency.

;;; Code:

(require 'ert)
(require 'buffer-url)
(require 'crate-buffer-url)

(ert-deftest crate-buffer-url-detail ()
  "A detail buffer answers its crates.io page and carries its provider."
  (with-temp-buffer
    (crate-mode)
    (setq-local crate-name "serde")
    (should (equal (crate-buffer-url--provider)
                   "https://crates.io/crates/serde"))
    (should (equal buffer-url-provider-functions
                   (list #'crate-buffer-url--provider)))
    (should (equal (buffer-url-get t)
                   "https://crates.io/crates/serde"))))

(ert-deftest crate-buffer-url-local-crate ()
  "A local crate buffer answers nil with no builtin fallback."
  (with-temp-buffer
    (crate-mode)
    (setq-local crate-name "my-crate")
    (setq-local crate-local-path "/tmp/my-crate")
    (should-not (crate-buffer-url--provider))
    (should (equal buffer-url-provider-functions
                   (list #'crate-buffer-url--provider)))
    (should-not (buffer-url-get t))))

(ert-deftest crate-buffer-url-plain-buffer ()
  "A buffer outside `crate-mode' answers nil."
  (with-temp-buffer
    (fundamental-mode)
    (setq-local crate-name "serde")
    (should-not (crate-buffer-url--provider))))

(ert-deftest crate-buffer-url-install-all ()
  "Installing the layer reaches a crate buffer that already exists."
  (with-temp-buffer
    (crate-mode)
    (setq-local buffer-url-provider-functions nil)
    (crate-buffer-url--install-all)
    (should (equal buffer-url-provider-functions
                   (list #'crate-buffer-url--provider)))))

(provide 'crate-buffer-url-test)

;;; crate-buffer-url-test.el ends here
