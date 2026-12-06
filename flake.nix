{
  description = "homelab-tools: hostneutrale Bausteine fuer media (Flatcar) und G12 (NixOS)";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs =
    { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems f;
    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          host-inventory = pkgs.callPackage ./nix/host-inventory-package.nix { };
          failed-units-watcher = pkgs.callPackage ./nix/failed-units-watcher-package.nix { };
          default = self.packages.${system}.host-inventory;
        }
      );

      nixosModules.host-inventory = import ./nix/host-inventory-module.nix;
      nixosModules.failed-units-watcher = import ./nix/failed-units-watcher-module.nix;

      checks = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          host-inventory-build = self.packages.${system}.host-inventory;
          failed-units-watcher-build = self.packages.${system}.failed-units-watcher;
          failed-units-watcher-nixos-test = import ./nix/failed-units-watcher-test.nix {
            inherit pkgs;
            failedUnitsWatcherModule = self.nixosModules.failed-units-watcher;
          };
        }
      );

      formatter = forAllSystems (system: nixpkgs.legacyPackages.${system}.nixfmt);
    };
}
