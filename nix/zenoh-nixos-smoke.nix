{
  pkgs,
  module,
  archive,
  image,
}:
let
  port = 17447;
  nodeIDs = {
    a = "03ad0000-0000-4000-8000-000000000001";
    b = "03ad0000-0000-4000-8000-000000000002";
  };
  timelineIDs = {
    a = "03bd0000-0000-4000-8000-000000000001";
    b = "03bd0000-0000-4000-8000-000000000002";
  };
in
pkgs.testers.runNixOSTest {
  name = "gnostic-zenoh-services";
  nodes.machine =
    { lib, ... }:
    {
      imports = [ module ];
      virtualisation = {
        cores = 2;
        diskSize = 16384;
        memorySize = 2048;
      };
      services.gnostic = {
        enable = true;
        zenoh = { enable = true; inherit port; };
        nodes = lib.mapAttrs (name: _: {
          inherit image;
          configFile = "/etc/gnostic/${name}.json";
        }) nodeIDs;
      };
      environment.etc = lib.mapAttrs' (
        name: id:
        lib.nameValuePair "gnostic/${name}.json" {
          text = builtins.toJSON {
            schemaVersion = 2;
            node = {
              inherit id;
              kind = "node";
              approvalMode = "auto";
              logLevel = "info";
            };
            broker = {
              inherit port;
              transport = "zenoh";
              host = "127.0.0.1";
              namespace = "gnostic-nixos-test";
            };
            timelines = [
              {
                id = timelineIDs.${name};
                title = "Timeline ${name}";
              }
            ];
          };
        }
      ) nodeIDs;
      systemd.services =
        {
          load-gnostic-image = {
            description = "Load the Gnostic test image into system Podman";
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart = "${pkgs.podman}/bin/podman load --input ${archive}";
            };
          };
        }
        // lib.mapAttrs' (
          name: _:
          lib.nameValuePair "podman-gnostic-${name}" {
            requires = [ "load-gnostic-image.service" ];
            after = [ "load-gnostic-image.service" ];
          }
        ) nodeIDs;
    };

  testScript = ''
    def discover(node, timeline):
        machine.wait_until_succeeds(
            f"timeout 15 podman exec gnostic-{node} gnostic inspect list "
            f"--config /etc/gnostic/config.json --type timeline --format json "
            f"| grep -Fi {timeline}",
            timeout=90,
        )

    machine.start()
    machine.wait_for_open_port(${toString port})
    machine.wait_for_unit("load-gnostic-image.service", timeout=600)
    machine.wait_for_unit("podman-gnostic-a.service", timeout=60)
    machine.wait_for_unit("podman-gnostic-b.service", timeout=60)
    discover("a", "${timelineIDs.b}")
    discover("b", "${timelineIDs.a}")
    machine.succeed("test $(stat -c %u:%g:%a /var/lib/gnostic/a) = 65532:65532:700")
    machine.succeed("test $(stat -c %u:%g:%a /var/lib/gnostic/b) = 65532:65532:700")

    containers = machine.succeed("podman inspect -f '{{.Id}}' gnostic-a gnostic-b")
    machine.succeed("systemctl restart gnostic-zenohd.service")
    machine.wait_for_open_port(${toString port})
    discover("a", "${timelineIDs.b}")
    discover("b", "${timelineIDs.a}")
    assert containers == machine.succeed("podman inspect -f '{{.Id}}' gnostic-a gnostic-b")
  '';
}
