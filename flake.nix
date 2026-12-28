{
  description = "Strata local LLM server packaged for NixOS";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    nix2container = {
      url = "github:nlewo/nix2container";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    strata = {
      url = "github:Niko1221/Strata";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      nix2container,
      strata,
    }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        config.allowUnfree = true;
      };
      root = /. + builtins.unsafeDiscardStringContext strata;
      common = pkgs.callPackage ./nix/common.nix { inherit root; };
      strataPackage = pkgs.callPackage ./nix/strata.nix { inherit common; };
      docker = pkgs.callPackage ./nix/docker.nix {
        inherit common root;
        n2c = nix2container.packages.${system}.nix2container;
      };
    in
    {
      packages.${system} = {
        default = strataPackage;
        strata-sycl = strataPackage;
        inherit docker;
        engine = common.mainEnginePackage;
        engine-dsv41 = common.dsv41EnginePackage;
        engine-glimmer = common.glimmerEnginePackage;
        engine-q4-lite = common.q4LiteEnginePackage;
      };

      checks.${system} = {
        inherit (self.packages.${system})
          default
          engine
          engine-dsv41
          engine-glimmer
          engine-q4-lite
          ;
      };

      nixosModules.default = import ./nix/module.nix { inherit self; };
    };
}
