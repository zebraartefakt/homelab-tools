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
          default = self.packages.${system}.host-inventory;
        }
      );

      nixosModules.host-inventory = import ./nix/host-inventory-module.nix;

      checks = forAllSystems (system: {
        host-inventory-build = self.packages.${system}.host-inventory;
      });

      formatter = forAllSystems (system: nixpkgs.legacyPackages.${system}.nixfmt);
    };
}
