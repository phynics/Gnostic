{
  nixpkgs,
  pkgs,
  system,
  module,
}:
let
  evaluate = extra: (nixpkgs.lib.nixosSystem {
    inherit system;
    modules = [
      module
      {
        system.stateVersion = "26.05";
        boot.loader.grub.enable = false;
        fileSystems."/" = { device = "/dev/vda"; fsType = "ext4"; };
      }
      extra
    ];
  }).config;
  node = {
    image = "localhost/gnostic:test";
    configFile = "/etc/gnostic/node.json";
  };
  empty = evaluate { };
  config = evaluate {
    services.gnostic = {
      enable = true;
      broker.enable = true;
      nodes = {
        a = node // { environmentFiles = [ "/run/secrets/provider.env" ]; };
        b = node // { configFile = "/etc/gnostic/other.json"; };
      };
    };
  };
  containers = config.virtualisation.oci-containers.containers;
  a = containers.gnostic-a;
  b = containers.gnostic-b;
  broker = builtins.head config.services.mosquitto.listeners;
  bad = evaluate {
    services.gnostic = {
      enable = true;
      nodes.a = node;
      nodes.b = node // { stateDirectory = "/var/lib/gnostic/a/nested"; };
    };
  };
in
assert empty.virtualisation.oci-containers.containers == { };
assert builtins.all (entry: entry.assertion) config.assertions;
assert config.virtualisation.oci-containers.backend == "podman";
assert a.cmd == [ "serve" "--config" "/etc/gnostic/config.json" ];
assert a.user == "65532:65532" && a.pull == "never";
assert a.environmentFiles == [ "/run/secrets/provider.env" ];
assert a.environment.GNOSTIC_STATE_HOME == "/var/lib/gnostic";
assert builtins.elem "/etc/gnostic/node.json:/etc/gnostic/config.json:ro" a.volumes;
assert builtins.elem "--tmpfs=/etc/gnostic:rw,nosuid,nodev,mode=1777" a.extraOptions;
assert builtins.elem "/var/lib/gnostic/a:/var/lib/gnostic:rw" a.volumes;
assert builtins.elem "/var/lib/gnostic/b:/var/lib/gnostic:rw" b.volumes;
assert config.systemd.tmpfiles.settings."10-gnostic"."/var/lib/gnostic/a".d.mode == "0700";
assert broker.address == "127.0.0.1" && broker.port == 1884;
assert builtins.elem "mosquitto.service" config.systemd.services.podman-gnostic-a.after;
assert builtins.any (
  entry: !entry.assertion && entry.message == "Gnostic Nodes must have distinct, non-overlapping state directories."
) bad.assertions;
pkgs.runCommand "gnostic-nixos-module-check" { } "touch $out"
