{
  pkgs,
  dockerd ? "${pkgs.docker.moby}/bin/dockerd",
  # How long to wait for the daemon's API.
  seconds ? 30,
}:
# Docker for the user of a box (mkGoblin's boxlite.docker): starts nixpkgs' own
# rootful dockerd while the box is set up. The patched engine for scopes is in
# packages/docker. It uses no tools of the image, which may be a custom one.
let
  settings = (pkgs.formats.json { }).generate "goblins-box-docker.json" {
    # On the box's own disk: no file grant or scope storage can be below /run.
    data-root = "/run/goblins/docker-data";
    exec-root = "/run/docker";
    pidfile = "/run/docker.pid";
    # The local driver rotates containers' logs.
    log-driver = "local";
  };
  script = pkgs.writeShellApplication {
    name = "goblins-box-docker";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linuxMinimal
    ];
    runtimeEnv = {
      DOCKERD = dockerd;
      CLIENT = "${pkgs.docker-client}/bin/docker";
      SETTINGS = settings;
      CERTIFICATES = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      SECONDS_TO_WAIT = seconds;
    };
    text = builtins.readFile ./accounts.sh + builtins.readFile ./start.sh;
  };
in
script.overrideAttrs (old: {
  # Who counts as another user of the socket's group. The agent is 1000:1000.
  checkPhase = old.checkPhase + ''
    source ${./accounts.sh}
    expect() {
      printf '%b' "$2" > passwd
      printf '%b' "$3" > group
      found=$(others_in_group 1000 1000 passwd group)
      if [ "$found" != "$1" ]; then
        echo "passwd $2, group $3: found '$found', not '$1'" >&2
        exit 1
      fi
    }
    own='root:x:0:0::/:/bin/sh\nagent:x:1000:1000::/:/bin/sh\n'
    expect "" "$own" 'root:x:0:\nagent:x:1000:\n'
    # Root, another name for the same user, and a member without an account.
    expect "" "''${own}dev:x:1000:1000::/:/bin/sh\n" 'agent:x:1000:root,dev,gone\n'
    expect "" "''${own}web:x:33:33::/:/bin/sh\n" 'other:x:100:web\nagent:x:1000:\n'
    expect web "''${own}web:x:33:1000::/:/bin/sh\n" 'agent:x:1000:\n'
    expect web "''${own}web:x:33:33::/:/bin/sh\n" 'staff:x:1000:dev,web\nagent:x:1000:\n'
    # The image's own agent is not the goblin's user.
    expect agent 'root:x:0:0::/:/bin/sh\nagent:x:2000:2000::/:/bin/sh\nagent:x:1000:1000::/:/bin/sh\n' \
      'staff:x:1000:agent\nagent:x:1000:\n'
    # The runner adds the user to an image's file whose last line has no newline.
    source ${../vm-runner/src/managed-files.sh}
    printf 'root:x:0:0::/:/bin/sh\nweb:x:33:33::/:/bin/sh' > passwd
    printf 'staff:x:1000:web' > group
    append passwd agent:x:1000:1000::/:/bin/sh
    append group agent:x:1000:
    expect web "$(cat passwd)" "$(cat group)"
    [ "$(tail -n 1 group)" = agent:x:1000: ]
    # The last line may have no newline.
    expect web "''${own}web:x:33:33::/:/bin/sh" 'staff:x:1000:web'
  '';
})
