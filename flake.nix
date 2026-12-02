{
  description = "Gnostic Linux deployment and container test tools";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/9aa1957a97793db1ac0df0b9f6a9d1da286a24f9";

  outputs =
    { nixpkgs, ... }:
    let
      eachSystem = nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" ];
      pkgsFor = system: nixpkgs.legacyPackages.${system};
      tools = pkgs: with pkgs; [ coreutils git gnumake util-linux ];
      targets = {
        two-node-smoke = "two-node-smoke";
        verify = "verify";
        soak = "soak";
      };
      module = import ./nix/module.nix;
    in
    {
      nixosModules.gnostic = module;
      nixosModules.default = module;

      packages = eachSystem (
        system:
        let
          pkgs = pkgsFor system;
        in
        {
          build-node-image = pkgs.writeShellApplication {
            name = "build-node-image";
            runtimeInputs = tools pkgs;
            text = builtins.readFile ./nix/build-node-image.sh;
          };
          node-image-smoke = pkgs.writeShellApplication {
            name = "node-image-smoke";
            runtimeInputs = [ pkgs.coreutils ];
            text = builtins.readFile ./nix/node-image-smoke.sh;
          };
        }
        // builtins.mapAttrs (
          name: target:
          pkgs.writeShellApplication {
            inherit name;
            runtimeInputs = tools pkgs;
            text = ''
              exec make ${target} "$@"
            '';
          }
        ) targets
      );

      devShells = eachSystem (system: {
        default = (pkgsFor system).mkShell {
          packages = tools (pkgsFor system) ++ (with pkgsFor system; [ jq nodejs_22 ]);
        };
      });

      checks = eachSystem (system: {
        nixos-module = import ./nix/module-check.nix {
          inherit nixpkgs system module;
          pkgs = pkgsFor system;
        };
      });
    };
}
