{ pkgs, ghostty-vt }:
let
  supervisor = import ../supervisor-bwrap { inherit pkgs ghostty-vt; };
in
import ../../nix/builders/rust.nix {
  inherit pkgs;
  package = "goblins-controller";
  source = ./.;
  # Actor tests execute the separate production binary; its implementation
  # libraries are absent from this package's source and Cargo graph.
  checkEnv.GOBLINS_TEST_SUPERVISOR_EXECUTABLE = "${supervisor}/bin/goblins-supervisor-bwrap";
  # A running daemon may outlive the profile generation that launched it.
  runtimeReferences = [
    supervisor
    pkgs.nix
  ];
  libs = [
    ../../libs/unix
    ../../libs/runtime
    ../../libs/api
    ../../libs/jsonrpc
  ];
  testPackages = [
    "goblins-unix"
    "goblins-runtime"
    "goblins-protocol"
    "goblins-jsonrpc"
  ];
}
