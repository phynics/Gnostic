{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkEnableOption mkIf mkMerge mkOption types;
  cfg = config.services.gnostic;
  absolutePath = types.addCheck types.str (
    path:
    lib.hasPrefix "/" path
    && !(lib.hasInfix ":" path)
    && lib.all (part: !(builtins.elem part [ "" "." ".." ])) (lib.splitString "/" (lib.removePrefix "/" path))
  );
  zenohRouter = (import ./zenoh.nix { inherit pkgs; }).zenoh-router;
  containerName = name: "gnostic-${name}";
  serviceName = name: "podman-${containerName name}";
  stateDirs = lib.mapAttrsToList (_: node: node.stateDirectory) cfg.nodes;
  stateDirsOverlap = lib.any (
    parent: lib.any (child: lib.hasPrefix "${parent}/" child) stateDirs
  ) stateDirs;
in
{
  options.services.gnostic = {
    enable = mkEnableOption "Gnostic Nodes running in Podman";

    broker = {
      enable = mkEnableOption "a loopback Mosquitto broker for Gnostic testing";
      port = mkOption {
        type = types.port;
        default = 1884;
        description = "Loopback port for the test broker. Set the same port in each Node manifest.";
      };
    };

    zenoh = {
      enable = mkEnableOption "a loopback Zenoh router for Gnostic testing";
      port = mkOption {
        type = types.ints.between 1 65535;
        default = 7447;
        description = "TCP loopback port for the test router. Set the same port in each Zenoh Node manifest.";
      };
    };

    nodes = mkOption {
      default = { };
      description = "Nodes to run, keyed by their systemd instance name.";
      type = types.attrsOf (types.submodule ({ name, ... }: {
        options = {
          image = mkOption {
            type = types.nonEmptyStr;
            description = "OCI image reference. For a registry image, prefer a digest.";
            example = "localhost/gnostic:0.5-dev";
          };
          pull = mkOption {
            type = types.enum [ "never" "missing" ];
            default = "never";
            description = "Whether Podman can pull an image that is absent from its local store.";
          };
          configFile = mkOption {
            type = absolutePath;
            description = "Host manifest path, readable by the Node UID. Keep secrets outside the Nix store.";
            example = "/etc/gnostic/node-a.json";
          };
          stateDirectory = mkOption {
            type = absolutePath;
            default = "/var/lib/gnostic/${name}";
            description = "Private host directory for this Node's Gnostic and reference Runtime state.";
          };
          environmentFiles = mkOption {
            type = types.listOf absolutePath;
            default = [ ];
            description = "Host environment file paths read by Podman for the Node process.";
          };
          volumes = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = "Extra Podman volumes, for example read-only Workspace mounts.";
          };
          uid = mkOption {
            type = types.ints.positive;
            default = 65532;
            description = "Numeric user ID for the container and state directory.";
          };
          gid = mkOption {
            type = types.ints.positive;
            default = 65532;
            description = "Numeric group ID for the container and state directory.";
          };
        };
      }));
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      assertions = [
        {
          assertion = cfg.nodes != { };
          message = "services.gnostic.enable requires at least one Node.";
        }
        {
          assertion = lib.all (name: builtins.match "[a-zA-Z0-9][a-zA-Z0-9_-]*" name != null) (builtins.attrNames cfg.nodes);
          message = "Gnostic Node keys must be valid Podman container names.";
        }
        {
          assertion = lib.length stateDirs == lib.length (lib.unique stateDirs) && !stateDirsOverlap;
          message = "Gnostic Nodes must have distinct, non-overlapping state directories.";
        }
        {
          assertion = !(cfg.broker.enable && cfg.zenoh.enable && cfg.broker.port == cfg.zenoh.port);
          message = "The Gnostic Mosquitto broker and Zenoh router need distinct TCP ports.";
        }
      ];

      virtualisation.podman.enable = lib.mkDefault true;
      virtualisation.oci-containers.backend = "podman";
      virtualisation.oci-containers.containers = lib.mapAttrs' (
        name: node:
        lib.nameValuePair (containerName name) {
          inherit (node) image pull environmentFiles;
          user = "${toString node.uid}:${toString node.gid}";
          cmd = [ "serve" "--config" "/etc/gnostic/config.json" ];
          environment = {
            HOME = "/var/lib/gnostic";
            GNOSTIC_STATE_HOME = "/var/lib/gnostic";
          };
          volumes = [
            "${node.configFile}:/etc/gnostic/config.json:ro"
            "${node.stateDirectory}:/var/lib/gnostic:rw"
          ] ++ node.volumes;
          extraOptions = [
            "--network=host"
            "--read-only"
            "--tmpfs=/tmp:rw,nosuid,nodev,mode=1777"
            # The CLI creates a sibling lock even when reading the bind-mounted manifest.
            "--tmpfs=/etc/gnostic:rw,nosuid,nodev,mode=1777"
            "--cap-drop=all"
            "--security-opt=no-new-privileges"
          ];
        }
      ) cfg.nodes;
      systemd.tmpfiles.settings."10-gnostic" = lib.mapAttrs' (
        _: node:
        lib.nameValuePair node.stateDirectory {
          d = {
            mode = "0700";
            user = toString node.uid;
            group = toString node.gid;
          };
        }
      ) cfg.nodes;
    }
    (mkIf cfg.broker.enable {
      services.mosquitto = {
        enable = true;
        listeners = lib.mkAfter [
          {
            address = "127.0.0.1";
            port = cfg.broker.port;
            omitPasswordAuth = true;
            settings.listener_allow_anonymous = true;
            acl = [ "pattern readwrite coaty/3/#" ];
          }
        ];
      };
      systemd.services = lib.mapAttrs' (
        name: _:
        lib.nameValuePair (serviceName name) {
          after = [ "mosquitto.service" ];
          wants = [ "mosquitto.service" ];
        }
      ) cfg.nodes;
    })
    (mkIf cfg.zenoh.enable {
      systemd.services = {
        gnostic-zenohd = {
          description = "Loopback Zenoh router for Gnostic";
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            DynamicUser = true;
            ExecStart = "${zenohRouter}/bin/zenohd --no-multicast-scouting -l tcp/127.0.0.1:${toString cfg.zenoh.port}";
            Restart = "on-failure";
          };
        };
      }
      // lib.mapAttrs' (
        name: _:
        lib.nameValuePair (serviceName name) {
          after = [ "gnostic-zenohd.service" ];
          wants = [ "gnostic-zenohd.service" ];
        }
      ) cfg.nodes;
    })
  ]);
}
