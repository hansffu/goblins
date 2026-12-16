{ host, mkGoblinsManifest }:
args@{
  goblins,
  scopes ? { },
  docker ? null,
  editor ? { },
  worktrees ? { },
}:
let
  config = mkGoblinsManifest args;
in
host.withManifest config
// {
  inherit config goblins host;
  inherit (host) helper supervisor;
}
