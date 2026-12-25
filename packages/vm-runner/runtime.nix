{ pkgs }:
# BoxLite's prebuilt runtime, patched for NixOS: the shim that runs the VM, the
# guest's kernel, and the tools BoxLite starts. BOXLITE_RUNTIME_DIR names it.
let
  version = "0.17.4";
  # Only for the licence texts. NOTICE.md names the same commits.
  source =
    owner: repo: rev: hash:
    pkgs.fetchFromGitHub {
      inherit
        owner
        repo
        rev
        hash
        ;
    };
  boxlite =
    source "boxlite-ai" "boxlite" "a5002debdb2d0a0ac82a0cb8117b24aef0128225"
      "sha256-1oBTfQJIRSmEG2jSCSUO8/tQcM+NxS418EJbG9Owfs4=";
  libkrun =
    source "boxlite-ai" "libkrun" "a66775ca9f93a2662031c366a6c5d7b9da0e3bc3"
      "sha256-MCveeUua3cldCmi3TLxb/wbI+vD3BJhlr8bMfaESgBM=";
  # Also how the guest's kernel was configured and built.
  libkrunfw =
    source "boxlite-ai" "libkrunfw" "e0c706d521ecb78d525bf45395d9cbd3410b43e9"
      "sha256-HuiwSnOD9GNqOmxRaFo2wj1q52/x1QhpYIYBbjiqdBU=";
  bubblewrap =
    source "containers" "bubblewrap" "9ca3b05ec787acfb4b17bed37db5719fa777834f"
      "sha256-8IDMLQPeO576N1lizVudXUmTV6hNOiowjzRpEWBsZ+U=";
  e2fsprogs =
    source "tytso" "e2fsprogs" "da631e117dcf8797bfda0f48bdaa05ac0fbcf7af"
      "sha256-W3oymxRS4gcyYvIHKgN6Bll8HkanrL+2y6vq83EWGcg=";
  # The guest's kernel with bridges, NAT and packet filtering, which Docker needs
  # and the kernel in BoxLite's own release lacks. The same Linux version and ABI.
  firmware = pkgs.fetchurl {
    url = "https://github.com/boxlite-ai/libkrunfw/releases/download/v5.4.0/libkrunfw-dind-x86_64.tgz";
    hash = "sha256-KL2KoFps8FTzro2StdAls6Jzn7RQJcUFjsc3GR0zi3w=";
  };
in
pkgs.stdenvNoCC.mkDerivation {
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
    mkdir -p "$out"
    cp -r . "$out"
    mkdir firmware
    tar -xzf ${firmware} -C firmware
    # The VM loads this name from the shim's folder.
    install -m555 firmware/lib64/libkrunfw.so.5 "$out/libkrunfw.so.5"
    for tool in bwrap debugfs mke2fs; do
      patchelf --set-interpreter ${pkgs.stdenv.cc.bintools.dynamicLinker} \
        --set-rpath ${
          pkgs.lib.makeLibraryPath [
            pkgs.glibc
            pkgs.libcap
          ]
        } "$out/$tool"
    done
    # An image with a Nix store runs out of inodes with the default ratio.
    mv "$out/mke2fs" "$out/.mke2fs"
    printf '#!${pkgs.runtimeShell}\nexec %s/.mke2fs -i 4096 "$@"\n' "$out" > "$out/mke2fs"
    chmod +x "$out/mke2fs"

    doc=$out/share/doc/boxlite-runtime
    install -Dm444 ${./NOTICE.md} "$doc/NOTICE.md"
    install -Dm444 -t "$doc/boxlite" ${boxlite}/{LICENSE,NOTICE}
    install -Dm444 ${boxlite}/src/vmm/src/virtio/fs/LICENSE "$doc/boxlite/LICENSE.BSD-3-Clause"
    install -Dm444 -t "$doc/libkrun" ${libkrun}/LICENSE
    install -Dm444 -t "$doc/libkrunfw" ${libkrunfw}/{LICENSE-GPL-2.0-only,LICENSE-LGPL-2.1-only,README.md}
    install -Dm444 -t "$doc/libkrunfw" ${libkrunfw}/config-patches/0001-dind-kernel-config.patch
    install -Dm444 -t "$doc/libkrunfw" firmware/share/doc/libkrunfw-dind/{kernel.config,manifest.json}
    install -Dm444 -t "$doc/bubblewrap" ${bubblewrap}/COPYING
    install -Dm444 -t "$doc/e2fsprogs" ${e2fsprogs}/NOTICE
  '';
}
