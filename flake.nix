{
  description = "Gnostic Linux deployment and container test tools";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/26.05";

  outputs =
    { nixpkgs, ... }:
    let
      eachSystem = nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" ];
      pkgsFor = system: nixpkgs.legacyPackages.${system};
      tools = pkgs: with pkgs; [ coreutils git gnumake util-linux ];
      targets = {
        two-node-smoke = "two-node-smoke";
        zenoh-smoke = "zenoh-smoke";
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
            runtimeInputs = tools pkgs ++ [ pkgs.python3 ];
            text = builtins.readFile ./nix/build-node-image.sh;
          };
          zenoh-nixos-smoke = pkgs.writeShellApplication {
            name = "zenoh-nixos-smoke";
            runtimeInputs = [ pkgs.coreutils ];
            text = ''
              if (( $# != 2 )); then
                echo "Usage: zenoh-nixos-smoke IMAGE_ARCHIVE IMAGE_REFERENCE" >&2
                exit 2
              fi
              GNOSTIC_TEST_IMAGE_ARCHIVE=$(realpath -e -- "$1")
              export GNOSTIC_TEST_IMAGE_ARCHIVE
              export GNOSTIC_TEST_IMAGE_REFERENCE="$2"
              exec nix build --no-link --impure -L --expr '
                let
                  pkgs = import ${pkgs.path} { system = "${system}"; };
                in import ${./nix}/zenoh-nixos-smoke.nix {
                  inherit pkgs;
                  module = import ${./nix}/module.nix;
                  archive = builtins.path {
                    path = builtins.toPath (builtins.getEnv "GNOSTIC_TEST_IMAGE_ARCHIVE");
                    name = "gnostic-zenoh-test-image.tar";
                  };
                  image = builtins.getEnv "GNOSTIC_TEST_IMAGE_REFERENCE";
                }
              '
            '';
          };
          node-image-smoke = pkgs.writeShellApplication {
            name = "node-image-smoke";
            runtimeInputs = [ pkgs.coreutils ];
            text = builtins.readFile ./nix/node-image-smoke.sh;
          };
        }
        // import ./nix/zenoh.nix { inherit pkgs; }
        // builtins.mapAttrs (
          name: target:
          pkgs.writeShellApplication {
            inherit name;
            runtimeInputs =
              tools pkgs
              ++ nixpkgs.lib.optional (target == "zenoh-smoke") pkgs.python3
              ++ nixpkgs.lib.optional (target == "verify") pkgs.nodejs_22;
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
