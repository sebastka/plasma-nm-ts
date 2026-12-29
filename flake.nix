{
  description = "Tailscale integration for NetworkManager and the KDE Plasma network applet";

  inputs.nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      forAllSystems =
        f:
        nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" ] (
          system: f nixpkgs.legacyPackages.${system}
        );
    in
    {
      packages = forAllSystems (pkgs: rec {
        plasma-nm-ts = pkgs.kdePackages.callPackage ./nix/package.nix { };
        default = plasma-nm-ts;
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          inputsFrom = [ self.packages.${pkgs.stdenv.hostPlatform.system}.default ];
          # The plasma-nm plugin needs it, see ui/CMakeLists.txt
          PLASMA_NM_SOURCE_DIR = pkgs.srcOnly pkgs.kdePackages.plasma-nm;
          # CI's linters, and what scripts/repo-settings.sh needs
          packages = with pkgs; [
            actionlint
            gh
            jq
            shellcheck
            yamllint
            zizmor
          ];
        };
      });

      checks = forAllSystems (pkgs: {
        warnings-as-errors =
          self.packages.${pkgs.stdenv.hostPlatform.system}.default.overrideAttrs
            (old: {
              cmakeFlags = old.cmakeFlags ++ [ (pkgs.lib.cmakeBool "CMAKE_COMPILE_WARNING_AS_ERROR" true) ];
            });
      });

      nixosModules.default = import ./nix/module.nix;
    };
}
