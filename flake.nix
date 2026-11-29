{
  description = "record-fdb — a relational-logic store on FoundationDB";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs { inherit system; };
        # UTF-8 locale so Elixir/OTP runs utf8, not latin1.
        localeEnv = {
          LANG = "C.UTF-8";
          LC_ALL = "C.UTF-8";
          ELIXIR_ERL_OPTIONS = "+fnu";
        };
        # Toolchains pinned here; CI/CD run the flake rather than ad-hoc installs.
        common = [
          pkgs.elan            # Lean toolchain manager (lean-toolchain pins the version)
          pkgs.clang
          pkgs.pkg-config
          pkgs.foundationdb    # client + server for the integration gates
          pkgs.beam.packages.erlang.elixir
          pkgs.glibcLocales
        ];
        # llvm-mingw (ucrt) for the Windows cross-build is added per-system where available.
      in {
        devShells.default = pkgs.mkShell ({
          packages = common;
        } // localeEnv);

        # `nix flake check` runs the spec build + integration gates (filled in per milestone).
        checks = { };
      });
}
