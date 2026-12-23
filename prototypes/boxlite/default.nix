# BoxLite 0.17.4 patched for NixOS, its Python package, and what the guest
# uses. Throwaway: step 3 of docs/specs/BOXLITE-PLAN.org packages it properly.
let
  lock = builtins.fromJSON (builtins.readFile ../../flake.lock);
  pkgs = import (fetchTree lock.nodes.${lock.nodes.root.inputs.nixpkgs}.locked) {
    system = "x86_64-linux";
  };
  inherit (pkgs) lib;
  version = "0.17.4";

  runtime = pkgs.stdenvNoCC.mkDerivation {
    pname = "boxlite-runtime";
    inherit version;
    src = pkgs.fetchurl {
      url = "https://github.com/boxlite-ai/boxlite/releases/download/v${version}/boxlite-runtime-v${version}-linux-x64-gnu.tar.gz";
      hash = "sha256-v2aN59NGXheLUuwwtYXqacf3BCb7GSPvP5Ac0iJzglw=";
    };
    nativeBuildInputs = [ pkgs.patchelf ];
    dontStrip = true;
    dontPatchELF = true;
    installPhase = ''
      mkdir $out
      cp -r . $out
      for f in bwrap debugfs mke2fs; do
        patchelf --set-interpreter ${pkgs.stdenv.cc.bintools.dynamicLinker} \
          --set-rpath ${
            lib.makeLibraryPath [
              pkgs.glibc
              pkgs.libcap
            ]
          } $out/$f
      done
      # An image with a Nix store runs out of inodes with the default ratio.
      mv $out/mke2fs $out/.mke2fs
      printf '#!${pkgs.runtimeShell}\nexec %s/.mke2fs -i 4096 "$@"\n' $out > $out/mke2fs
      chmod +x $out/mke2fs
    '';
  };

  python = pkgs.python314;
  boxlite = python.pkgs.buildPythonPackage {
    pname = "boxlite";
    inherit version;
    format = "wheel";
    src = pkgs.fetchurl {
      url = "https://files.pythonhosted.org/packages/df/ba/c9d95afaf7bf67bfc808a6e9e020c1c2275d34e1d02ed4d93e89504e0cb5/boxlite-${version}-cp314-cp314-manylinux_2_28_x86_64.whl";
      hash = "sha256-VhUsFjIN69Y0wtfPSo+P6CKhjgYI8xqBQrDcS8ml3/8=";
    };
    nativeBuildInputs = [ pkgs.autoPatchelfHook ];
    buildInputs = [ pkgs.stdenv.cc.cc.lib ];
    dontStrip = true;
  };

  guest = pkgs.buildEnv {
    name = "boxlite-guest-tools";
    paths = with pkgs; [
      bashInteractive
      bubblewrap
      coreutils
      nix
      python3
      util-linux
    ];
    pathsToLink = [ "/bin" ];
  };
in
pkgs.linkFarm "boxlite-prototype" {
  inherit runtime guest;
  python = python.withPackages (_: [ boxlite ]);
  closure = pkgs.closureInfo { rootPaths = [ guest ]; };
  # BoxLite's jail check runs "true" from PATH.
  coreutils = pkgs.coreutils;
}
