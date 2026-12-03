{ pkgs }:
let
  pins = builtins.fromJSON (builtins.readFile ./zenoh-artifacts.json);
  inherit (pins) version;
  architecture = pkgs.stdenv.hostPlatform.parsed.cpu.name;
  hashes = pins.linux.${architecture};
  target = "${architecture}-unknown-linux-gnu";

  artifact =
    component: hash: installPhase:
    pkgs.stdenvNoCC.mkDerivation {
      pname = component;
      inherit version installPhase;
      src = pkgs.fetchurl {
        url = "https://github.com/eclipse-zenoh/${component}/releases/download/${version}/${component}-${version}-${target}-standalone.zip";
        inherit hash;
      };
      sourceRoot = ".";
      dontConfigure = true;
      dontBuild = true;
      nativeBuildInputs = [ pkgs.unzip pkgs.autoPatchelfHook ];
      buildInputs = [ pkgs.stdenv.cc.cc.lib ];
    };
in
{
  zenoh-router =
    (artifact "zenoh" hashes.zenoh ''
      runHook preInstall
      install -Dm755 zenohd "$out/bin/zenohd"
      runHook postInstall
    '').overrideAttrs
      { meta.mainProgram = "zenohd"; };
  zenoh-sdk = artifact "zenoh-c" hashes.zenoh-c ''
    runHook preInstall
    mkdir -p "$out"
    cp -R include lib "$out/"
    substituteInPlace "$out/lib/pkgconfig/zenohc.pc" --replace-fail 'prefix=/usr/local' "prefix=$out"
    runHook postInstall
  '';
}
