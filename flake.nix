{
  description = "Browse Rust crates from Emacs";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    /**
      The house Emacs package build, ERT run, lint gate and formatter.
    */
    common.url = "github:nagy/common";

    /**
      Provides `lib/git.nix` with `mkGitRepository`, used to publish the
      README screenshot as a git branch.
    */
    nur-packages = {
      url = "github:nagy/nur-packages";
      flake = false;
    };

    /**
      The table library that `crate-tree-mode` derives from.  It is not in
      nixpkgs, so the package comes from its own flake; nixpkgs and the house
      part follow ours, so both packages are built by one Emacs.
    */
    emacs-list-mode = {
      url = "github:nagy/emacs-list-mode";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.common.follows = "common";
      inputs.flake-parts.follows = "flake-parts";
      inputs.treefmt-nix.follows = "treefmt-nix";
    };

    /**
      Optional buffer-url integration, built by this house too.
    */
    buffer-url = {
      url = "github:nagy/emacs-buffer-url";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.common.follows = "common";
      inputs.flake-parts.follows = "flake-parts";
      inputs.treefmt-nix.follows = "treefmt-nix";
    };
  };

  outputs =
    inputs@{
      flake-parts,
      treefmt-nix,
      common,
      nur-packages,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      imports = [
        treefmt-nix.flakeModule
        common.flakeModules.treefmt
        common.flakeModules.emacs
      ];

      /**
        The package is Elisp, but the rustdoc fixtures are built by rustc,
        so the outputs are only proven on the platform they were built on.
        Extend the list after a real build elsewhere.
      */
      systems = [ "x86_64-linux" ];

      perSystem =
        {
          pkgs,
          system,
          config,
          ...
        }:
        let
          /**
            Fixture crates-io.db for the test suite and the screenshot.
          */
          testCratesDb = pkgs.callPackage ./nix/test-crates-db.nix { };

          /**
            Rustdoc JSON of the test fixture crate.  The tree suite reads it
            through a placeholder, so the suite runs no rustc and parses the
            same document on every machine.
          */
          harnessDoc = pkgs.callPackage ./nix/harness-doc.nix { };

          /**
            The same fixture crate through the local-crate derivation, so a
            broken `tree-doc.nix` fails the check.
          */
          treeDoc = pkgs.callPackage ./nix/tree-doc.nix {
            crateDir = ./test/fixtures/harness;
            manifestPath = "Cargo.toml";
            libName = "harness";
          };

          /**
            Two fixtures are build-time paths, so the suite runs from a
            patched copy of the test tree.  The lint gate reads the source
            tree, where the placeholders stay.
          */
          testTree = pkgs.runCommandLocal "crate-tests" { } ''
            cp -r ${./test} $out
            chmod -R u+w $out
            substituteInPlace $out/crate-test.el \
              --replace-fail '@testCratesDb@' ${testCratesDb}
            substituteInPlace $out/crate-tree-test.el \
              --replace-fail '@testHarnessJson@' ${harnessDoc}/harness.json
          '';

          /**
            Needs Xvfb, so it stays out of `checks`.
          */
          screenshot = pkgs.callPackage ./nix/emacs-screenshot.nix {
            crateEl = config.packages.crate;
            inherit testCratesDb;
            nurLib = import "${nur-packages}/lib/git.nix" { inherit pkgs; };
          };
        in
        {
          /**
            Version, description, licence, homepage and maintainers come from
            the header of `crate.el`, the cargo and rustc store paths from the
            `;; NIX-EMACS-PROGRAM:` annotations above their defcustoms.  The
            ERT suite runs inside the package build, and the package is also
            `checks.crate`, which is what `nix flake check` gates.
          */
          nagy.emacs = {
            enable = true;
            src = ./.;
            name = "crate";

            /**
              The section tree is the detail view itself, and the item table
              derives from `list-mode`, so both libraries travel with the
              package and its users.
            */
            packageRequires = [
              pkgs.emacsPackages.magit-section
              inputs.emacs-list-mode.packages.${system}.default
            ];

            /**
              Evil and buffer-url reach the build alone: `evil-crate.el` and
              `crate-buffer-url.el` need them to byte-compile, while a user
              loads nothing extra.
            */
            buildRequires = [
              pkgs.emacsPackages.evil
              inputs.buffer-url.packages.${system}.default
            ];

            /**
              The two companion Nix files are addressed by the installed
              package, which holds no `nix` directory.  They name a path, not
              a program, so the annotation mechanism does not apply.
            */
            postPatch = ''
              substituteInPlace crate.el \
                --replace-fail '(defcustom crate-doc-nix-file nil' \
                  '(defcustom crate-doc-nix-file "${./nix/crate-doc.nix}"'
              substituteInPlace crate-tree.el \
                --replace-fail '(defcustom crate-tree-nix-file nil' \
                  '(defcustom crate-tree-nix-file "${./nix/tree-doc.nix}"'
            '';

            tests = {
              enable = true;
              dir = testTree;
              /**
                The suite byte-compiles itself with warnings as errors, which
                ERT alone does not do.
              */
              byteCompile = true;
            };

            /**
              `find-crate` has no `crate-` prefix, so it joins the list.
            */
            lint.prefixes = [ "find-crate" ];

            /**
              The four `with-eval-after-load` calls are deliberate, so only
              errors fail the gate.  package-lint assumes online ELPA, so
              magit-section and list-mode need a stub entry in both package
              tables.
            */
            lint.extraEval = [
              "(setq package-lint-batch-fail-on-warnings nil)"
              ''
                (advice-add (quote package-initialize) :after
                  (lambda (&rest _)
                    (dolist (name (quote (magit-section list-mode)))
                      (let ((desc (package-desc-create :name name :version (quote (3 0 0)) :reqs nil :kind (quote single) :archive "stub" :summary "stub")))
                        (push (cons name (list desc)) package-alist)
                        (push (cons name (list desc)) package-archive-contents)))))''
            ];

            /**
              The shell adds the tools the rustdoc path and the local-crate
              command shell out to; the wrapper brings magit-section and evil.
            */
            devShell.extraPackages = [
              pkgs.emacsPackages.magit-section
              pkgs.nix
              pkgs.sqlite
              pkgs.cargo
              pkgs.rustc
            ];
          };

          packages = {
            /**
              README screenshot as a dual light/dark SVG.
            */
            screenshot = screenshot.svg;
            /**
              The bare `.git` directory of the branch that the README links
              to.
            */
            inherit (screenshot) gitrepo;
          };

          checks = {
            /**
              The fixture JSON builds on its own, so a broken fixture crate
              fails here before the suite ever reads it.
            */
            harness-doc = harnessDoc;
            tree-doc = treeDoc;
          };
        };
    };
}
