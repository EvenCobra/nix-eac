{
  description = "nix-eac — EAC v2 gaming specialisation for NixOS";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs =
    { self, ... }:
    {
      nixosModules.nix-eac = import ./module.nix;
      nixosModules.default = self.nixosModules.nix-eac;
    };
}
