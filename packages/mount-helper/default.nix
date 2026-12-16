{ pkgs }:
import ../../nix/builders/rust.nix {
  inherit pkgs;
  package = "goblins-mount-helper";
  source = ./.;
  # Each session roots its helper even after a newer manifest becomes current.
  # Late grants and exec still need this generation's source and Bubblewrap.
  runtimeReferences = [
    pkgs.bubblewrap
    "${pkgs.path}"
  ];
  libs = [
    ../../libs/unix
    ../../libs/runtime
    ../../libs/api
    ../../libs/jsonrpc
  ];
}
