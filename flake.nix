{
  description = "pz-host-release: the restricted CI deploy routine for Pattern Zones NixOS hosts";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
    in
    {
      nixosModules.default = ./modules/pz-host-release.nix;

      checks.${system} = {
        unit = pkgs.runCommand "pz-host-release-unit" { nativeBuildInputs = [ pkgs.bash pkgs.util-linux ]; } ''
          bash ${./tests/pz-host-release.sh} ${./deploy} && touch $out
        '';
        module = import ./tests/module-eval.nix {
          inherit pkgs nixpkgs;
          module = self.nixosModules.default;
        };
        vm = import ./tests/pz-host-release-vm.nix {
          inherit pkgs;
          module = self.nixosModules.default;
        };
      };
    };
}
