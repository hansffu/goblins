{ pkgs }:
# The only package that links BoxLite. It has its own lock file, so neither the
# workspace nor an ordinary installation depends on BoxLite.
let
  runtime = import ./runtime.nix { inherit pkgs; };
  makeImage = options: import ./image.nix ({ inherit pkgs; } // options);
  inherit (pkgs) lib;
  libs = [
    "api"
    "init"
    "jsonrpc"
    "tunnel"
    "unix"
  ];
  build = {
    version = "0.1.0";
    sourceRoot = "source/packages/vm-runner";
    cargoLock.lockFile = ./Cargo.lock;
    nativeBuildInputs = [
      pkgs.pkg-config
      pkgs.protobuf
    ];
    buildInputs = [
      pkgs.sqlite
      pkgs.zstd
    ];
    # Use the pinned runtime instead of downloading one during the build.
    env.BOXLITE_DEPS_STUB = "1";
  };
  # The crates from the lock file, which take minutes to compile. Our own code
  # is empty here, so that only a change to a manifest compiles them again.
  dependencies = pkgs.rustPlatform.buildRustPackage (
    build
    // {
      pname = "goblins-vm-runner-dependencies";
      src = lib.fileset.toSource {
        root = ../..;
        fileset = lib.fileset.unions (
          [
            ./Cargo.toml
            ./Cargo.lock
          ]
          ++ map (name: ../../libs + "/${name}/Cargo.toml") libs
        );
      };
      postPatch = ''
        chmod -R u+w ../..
        mkdir src
        echo 'fn main() {}' > src/main.rs
        for lib in ${toString libs}; do
          mkdir ../../libs/$lib/src
          touch ../../libs/$lib/src/lib.rs
        done
        echo 'fn main() {}' > ../../libs/api/build.rs
      '';
      installPhase = "cp -r target $out";
      dontFixup = true;
    }
  );
  # Cache the tested executable without redistributing the BoxLite runtime.
  unwrapped = pkgs.rustPlatform.buildRustPackage (
    build
    // {
      pname = "goblins-vm-runner";
      src = lib.fileset.toSource {
        root = ../..;
        fileset = lib.fileset.unions (
          [
            ./Cargo.toml
            ./Cargo.lock
            ./src
          ]
          ++ map (name: ../../libs + "/${name}") libs
        );
      };
      # Cargo compares times: the dependencies are newer than their sources, and
      # our code is newer than its empty stand-in.
      preBuild = ''
        cp -r ${dependencies} target
        chmod -R u+w target
        find target -type f -exec touch -r target {} +
        find ../../packages ../../libs -name target -prune -o -type f -exec touch {} +
      '';
    }
  );
in
pkgs.runCommand "goblins-vm-runner-${build.version}"
  {
    nativeBuildInputs = [ pkgs.makeWrapper ];
    passthru = {
      inherit
        runtime
        makeImage
        dependencies
        unwrapped
        ;
      image = makeImage { };
    };
  }
  ''
    # BoxLite's jail check runs "true" from PATH.
    makeWrapper ${unwrapped}/bin/goblins-vm-runner "$out/bin/goblins-vm-runner" \
      --set BOXLITE_RUNTIME_DIR ${runtime} \
      --prefix PATH : ${pkgs.coreutils}/bin
  ''
