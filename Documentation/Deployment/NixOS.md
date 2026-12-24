# Test and deploy Gnostic on NixOS

The repository flake supplies the host tools and an opt-in NixOS module.
Swift builds and repository tests still run in the pinned development
container. The flake expects Podman to be installed and configured on the
host. Build and test from the checkout root to reuse its build cache.

## Run the fast checks

Run the following from the Gnostic checkout:

```sh
nix flake check
nix run .#two-node-smoke -- N=1
```

Use `nix run .#verify` for the full verification target and
`nix develop` to access the Make, Git, and fixture tooling. The first Swift
build takes longer. Later commands in the same checkout reuse the existing
build directory.

## Build and test a Node image

Choose a new tag for each revision you intend to deploy. The defaults build
debug binaries. Prefix the build command with `BUILD_CONFIGURATION=release`
to build the release products.

```sh
nix run .#build-node-image -- localhost/gnostic:0.5-test .testing/gnostic-0.5-test.tar
nix run .#node-image-smoke -- localhost/gnostic:0.5-test
```

The image contains `gnostic` and `gnostic-workspace-attach`. It contains no
Runtime: add yours in an image that derives from this one, or mount it. The image
derives from the development container, so it is a test deployment image. The
image smoke starts a disposable broker and a stand-in ACP process, and verifies
that a Node advertises its Runtime instance without provider credentials.

An image built as your user is in your rootless image store. The NixOS
service uses the system Podman store. Import the tested archive there with
`sudo podman load -i .testing/gnostic-0.5-test.tar` when you are ready to
deploy. For a registry image, configure its digest and set `pull = "missing"`.

## Configure Nodes

Import the module from your Gnostic flake input into a test machine's
NixOS configuration. For example:

```nix
{
  imports = [ inputs.gnostic.nixosModules.gnostic ];

  services.gnostic = {
    enable = true;
    broker.enable = true;
    nodes = {
      a = {
        image = "localhost/gnostic:0.5-test";
        configFile = "/etc/gnostic/node-a.json";
      };
      b = {
        image = "localhost/gnostic:0.5-test";
        configFile = "/etc/gnostic/node-b.json";
        volumes = [ "/srv/gnostic/workspace:/workspace-data:ro" ];
      };
    };
  };
}
```

Prepare the Node manifests as private host files outside the Nix store.
Each Node must have its own identity and must use the same transport and namespace
to discover the other Node. If you enable the MQTT test broker, set each
manifest's `broker.transport` to `mqtt` and its address to `127.0.0.1:1884`. The broker listens on loopback and
allows reads and writes under `coaty/3/` without authentication.
For a shared or remote broker, configure it separately and leave
`broker.enable` at its default.

The service mounts each manifest read-only. By default it runs as numeric
UID and GID `65532` and writes durable state under
`/var/lib/gnostic/<name>`. Ensure that UID can read the manifest and any
Workspace mounts. Use container paths in manifests, such as
`/workspace-data` for the example Workspace. Set the Runtime's command to its
path in the container. If the Runtime stores state, point it to a directory under
`/var/lib/gnostic`, and give each Runtime instance its own directory. Use Gnostic's Runtime secret settings for provider credentials.
Podman's `environmentFiles` configure the Node process. The ACP supervisor
forwards only its allowlist and the Runtime's configured environment.

### Module options

| Option under `services.gnostic` | Default | Purpose |
| --- | --- | --- |
| `enable` | `false` | Start the configured Nodes. |
| `broker.enable` | `false` | Start a loopback Mosquitto test broker. |
| `broker.port` | `1884` | Set the MQTT test broker port. |
| `zenoh.enable` | `false` | Start a loopback Zenoh test router. |
| `zenoh.port` | `7447` | Set the Zenoh test router TCP port. |
| `nodes.<name>.image` | Required | Select the OCI image. |
| `nodes.<name>.configFile` | Required | Bind-mount an absolute host manifest path read-only. |
| `nodes.<name>.pull` | `"never"` | Use the local image store, or set `"missing"` to allow a registry pull. |
| `nodes.<name>.stateDirectory` | `/var/lib/gnostic/<name>` | Persist this Node's state separately. |
| `nodes.<name>.environmentFiles` | `[]` | Supply environment files for the Node process. |
| `nodes.<name>.volumes` | `[]` | Add mounts such as read-only Workspace directories. |
| `nodes.<name>.uid`, `nodes.<name>.gid` | `65532` each | Set the container user and state directory ownership. |

After enabling the module on a test host, inspect the Node with
`systemctl status podman-gnostic-a` and
`journalctl -u podman-gnostic-a`. Use the
[T4 runbook](../Acceptance/T4-owner-acceptance.md) to exercise discovery,
remote Workspace calls, permissions, and recovery.

## Test a Zenoh deployment

The flake provides the pinned Zenoh 1.10.0 router and C SDK for
`x86_64-linux` and `aarch64-linux`. Run the router with
`nix run .#zenoh-router -- -l tcp/127.0.0.1:7447`. Build the C SDK with
`nix build .#zenoh-sdk`. Axoloty doesn't support or test Zenoh on
`aarch64-linux`, so use MQTT for a deployment there: set the manifest's
`broker.transport` to `mqtt`.

The development image contains the same releases, and a Linux build uses the
Zenoh adapter by default. `make zenoh-smoke` runs the transport tests against a
disposable loopback router inside that container.
See [ADR 0022](../Architecture/ADRs/0022-zenoh-transport.md) for the
transport decision and qualification scope.

To run a Node image on a disposable NixOS VM, run these commands from the
checkout root.

```sh
nix run .#build-node-image -- localhost/gnostic:zenoh-test .testing/gnostic-zenoh-test.tar
nix run .#zenoh-nixos-smoke -- .testing/gnostic-zenoh-test.tar localhost/gnostic:zenoh-test
```

The image builder saves a compressed OCI archive.
The VM test requires a Nix builder with the `kvm` system feature. It loads
the archive into system Podman, starts two Gnostic services, and checks
that each Node's Timeline is discoverable before and after restarting the
router. It checks that both containers stay running through router recovery.

To use the managed test router on a NixOS host, enable
`services.gnostic.zenoh.enable`. Use this `broker` object in each Node's manifest.

```json
{
  "transport": "zenoh",
  "host": "127.0.0.1",
  "port": 7447,
  "namespace": "gnostic-test"
}
```

If you set `services.gnostic.zenoh.port`, use that port in the manifest.
The managed router accepts connections on loopback and disables
multicast scouting. To use an external router, leave the managed router
disabled and set the router host and port in each manifest. Nodes that
need to communicate use the same transport and namespace. A Zenoh Node
can advertise up to 32 objects. Axoloty's shared 64-slot presence table
includes local and peer leases, including Node identities. See
[transport selection](../Compatibility/0.5.0.md#transport-selection) for the
effect on a Node with many Timelines. Inspect the managed router with
`journalctl -u gnostic-zenohd`.
