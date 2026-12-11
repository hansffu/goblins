{ pkgs, ghostty-vt }:
{
  builders = import ./builders { inherit pkgs ghostty-vt; };
  commonTools = import ./builders/common-tools.nix { inherit pkgs; };
}
