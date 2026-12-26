{
  pkgs,
  package,
  source,
  libs,
  testPackages ? [ ],
  checkEnv ? { },
  runtimeReferences ? [ ],
  nativeBuildInputs ? [ ],
  buildInputs ? [ ],
}:
let
  root = ../../.;
  members = (builtins.fromTOML (builtins.readFile ../../Cargo.toml)).workspace.members;
  inherit (pkgs) lib;
  packageName =
    member: (builtins.fromTOML (builtins.readFile (root + "/${member}/Cargo.toml"))).package.name;
  manifests = [
    ../../Cargo.toml
    ../../Cargo.lock
  ]
  ++ map (member: root + "/${member}/Cargo.toml") members;
  cargoDeps = pkgs.rustPlatform.importCargoLock {
    lockFile = ../../Cargo.lock;
    # Cargo vendors the workspace lockfile even for packages that do not link Ghostty.
    outputHashes."libghostty-vt-0.2.1" = "sha256-0Rapq4yJTsntPhsX1h+Wyqv28sRow1KPbuIjl1/PxNA=";
  };
  # Cargo discovers targets in every member, even with -p. Inert targets for
  # excluded members satisfy discovery; the selected package never uses them.
  postPatch = lib.concatMapStringsSep "\n" (member: ''
    if [ ! -d ${member}/src ]; then
      mkdir -p ${member}/src
      ${
        if lib.hasPrefix "libs/" member || lib.hasPrefix "features/" member then
          "touch ${member}/src/lib.rs"
        else
          "echo 'fn main() {}' > ${member}/src/main.rs"
      }
    fi
  '') members;

  # Build the common third-party crates once, including the protocol generator's
  # build dependencies. No Goblins sources or native Ghostty dependency here.
  dependencies = pkgs.rustPlatform.buildRustPackage {
    pname = "goblins-cargo-dependencies";
    version = "0.1.0";
    inherit cargoDeps;
    src = lib.fileset.toSource {
      inherit root;
      fileset = lib.fileset.unions manifests;
    };
    postPatch = postPatch + ''
      echo 'fn main() {}' > libs/api/build.rs
    '';
    # The API generator requests the same syn features (full, extra-traits)
    # as the CLI and TUI. One build now covers all three feature sets.
    cargoBuildFlags = [
      "-p"
      "goblins-controller"
    ];
    # Only empty stand-ins exist here. Remove every workspace artifact before
    # exporting, including binaries that cargoInstallHook would otherwise install.
    doCheck = false;
    installPhase = ''
      cargo clean --offline --release --target ${pkgs.stdenv.hostPlatform.rust.rustcTarget} \
        ${lib.concatMapStringsSep " " (member: "-p ${packageName member}") members}
      mv target "$out"
    '';
    dontFixup = true;
  };

  # Reuse compiled code only for the exact sources in each layer. The
  # consuming derivation still builds and runs its own test binaries.
  useTarget = target: ''
    cp -r ${target} target
    chmod -R u+w target
    find target -type f -exec touch -r target {} +
  '';
  buildLibrary =
    name: paths: target:
    pkgs.rustPlatform.buildRustPackage {
      pname = "${name}-dependencies";
      version = "0.1.0";
      inherit cargoDeps postPatch;
      src = lib.fileset.toSource {
        inherit root;
        fileset = lib.fileset.unions (manifests ++ paths);
      };
      preBuild = useTarget target;
      cargoBuildFlags = [
        "-p"
        name
      ];
      doCheck = false;
      installPhase = "mv target $out";
      dontFixup = true;
    };
  apiPaths = [
    ../../libs/api
    ../../libs/jsonrpc
  ];
  api = buildLibrary "goblins-protocol" apiPaths dependencies;
  runtime = buildLibrary "goblins-runtime" (
    apiPaths
    ++ [
      ../../libs/unix
      ../../libs/runtime
    ]
  ) api;
  uses = path: source == path || builtins.elem path libs;
  seed =
    if uses ../../libs/runtime then
      useTarget runtime
    else
      lib.optionalString (uses ../../libs/api) (useTarget api);
  # Library checks install no executables. Keep release assertions and
  # third-party optimizations, but don't optimize throwaway test code.
  libraryCheck = builtins.dirOf source == ../../libs;
  tests = [ package ] ++ testPackages;
  testProfile = names: ''
    cat >> Cargo.toml <<'EOF'
    [profile.release.package]
    ${lib.concatMapStringsSep "\n" (name: "${name}.opt-level = 0") (lib.unique names)}
    EOF
  '';
in
pkgs.rustPlatform.buildRustPackage (
  {
    inherit
      nativeBuildInputs
      buildInputs
      cargoDeps
      postPatch
      ;
    pname = package;
    version = "0.1.0";
    # Cargo needs every manifest, but only this package and its declared libraries
    # contribute source code. Unrelated source edits leave this derivation cached.
    src = lib.fileset.toSource {
      inherit root;
      fileset = lib.fileset.unions (manifests ++ [ source ] ++ libs);
    };
    passthru = { inherit dependencies; };
    postConfigure = seed;
    # Executable fixtures are supplied only to tests, never compiled as library
    # dependencies or embedded into production output through env! constants.
    # For applications cargoInstallHook saves the optimized binaries before
    # this hook. Test-support features also rebuild the runtime and supervisor.
    preCheck =
      (testProfile (
        tests
        ++ lib.optionals (uses ../../libs/supervisor || package == "goblins-controller") [
          "goblins-runtime"
          "goblins-supervisor"
        ]
      ))
      + lib.concatStringsSep "\n" (
        lib.mapAttrsToList (name: value: "export ${name}=${lib.escapeShellArg (toString value)}") checkEnv
      );
    postCheck = lib.optionalString (checkEnv != { }) (
      "unset " + lib.concatStringsSep " " (builtins.attrNames checkEnv)
    );
    # Retain host tools through the executable's existing GC root, without
    # adding per-launch Nix calls or mounting them in the sandbox.
    postInstall = lib.optionalString (runtimeReferences != [ ]) ''
      mkdir -p "$out/nix-support"
      echo "${builtins.toString runtimeReferences}" > "$out/nix-support/runtime-references"
    '';
    cargoBuildFlags = [
      "-p"
      package
    ];
    # A process for each test: a lock that a test drops is still held while another
    # test in the same process starts a program.
    useNextest = true;
    cargoTestFlags = [
      "--no-tests=pass"
    ]
    ++ lib.concatMap (name: [
      "-p"
      name
    ]) tests;
  }
  // lib.optionalAttrs libraryCheck {
    # Nextest builds the library. Match cargoBuildHook's strip setting so
    # skipping the redundant build phase preserves the dependency cache.
    dontBuild = true;
    env.CARGO_PROFILE_RELEASE_STRIP = "false";
    installPhase = "mkdir -p $out";
  }
)
