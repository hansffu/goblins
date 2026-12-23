{ pkgs }:
# The only package that links BoxLite. It has its own lock file, so neither the
# workspace nor an ordinary installation depends on BoxLite.
let
  runtime = import ./runtime.nix { inherit pkgs; };
  makeImage = options: import ./image.nix ({ inherit pkgs; } // options);
in
pkgs.rustPlatform.buildRustPackage {
  pname = "goblins-vm-runner";
  version = "0.1.0";
  src = pkgs.lib.fileset.toSource {
    root = ../..;
    fileset = pkgs.lib.fileset.unions [
      ./Cargo.toml
      ./Cargo.lock
      ./src
      ../../libs/api
      ../../libs/init
      ../../libs/jsonrpc
      ../../libs/tunnel
      ../../libs/unix
    ];
  };
  sourceRoot = "source/packages/vm-runner";
  cargoLock.lockFile = ./Cargo.lock;
  nativeBuildInputs = [
    pkgs.makeWrapper
    pkgs.pkg-config
    pkgs.protobuf
  ];
  buildInputs = [
    pkgs.sqlite
    pkgs.zstd
  ];
  # Use the pinned runtime instead of downloading one during the build.
  env.BOXLITE_DEPS_STUB = "1";
  # BoxLite's jail check runs "true" from PATH.
  postInstall = ''
    wrapProgram "$out/bin/goblins-vm-runner" \
      --set BOXLITE_RUNTIME_DIR ${runtime} \
      --prefix PATH : ${pkgs.coreutils}/bin
  '';
  passthru = {
    inherit runtime makeImage;
    image = makeImage { };
  };
}
