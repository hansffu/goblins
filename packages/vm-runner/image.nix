{
  pkgs,
  extraCommands ? "",
}:
# The default image for a box: a small system with its own Nix, as an OCI layout
# directory. It must meet the contract in docs/guides/BOX-IMAGES.org. extraCommands
# run in the image's root at the end, for the tests' broken image.
let
  root = pkgs.buildEnv {
    name = "goblins-box-root";
    paths = [
      pkgs.bashInteractive
      pkgs.bubblewrap
      pkgs.cacert
      pkgs.coreutils
      pkgs.nix
      pkgs.util-linuxMinimal
    ];
    pathsToLink = [
      "/bin"
      "/etc/ssl"
    ];
  };
  builders = map (i: "nixbld${toString i}") (pkgs.lib.range 1 32);
  archive = pkgs.dockerTools.buildImage {
    name = "goblins-box";
    tag = "latest";
    copyToRoot = root;
    # Registers every store path in the image in the guest's Nix database.
    includeNixDB = true;
    compressor = "none";
    extraCommands = ''
      chmod u+w etc
      mkdir -p etc/nix root usr/bin var/empty
      mkdir -m 1777 tmp
      ln -s ${pkgs.coreutils}/bin/env usr/bin/env
      {
        echo root:x:0:0:root:/root:/bin/sh
        id=30000
        for name in ${toString builders}; do
          id=$((id + 1))
          echo "$name:x:$id:30000:Nix build user:/var/empty:/bin/false"
        done
        echo nobody:x:65534:65534:nobody:/var/empty:/bin/false
      } > etc/passwd
      {
        echo root:x:0:
        echo nixbld:x:30000:${pkgs.lib.concatStringsSep "," builders}
        echo nogroup:x:65534:
      } > etc/group
      cat > etc/nix/nix.conf <<'CONF'
      build-users-group = nixbld
      experimental-features = nix-command flakes
      nix-path = nixpkgs=flake:nixpkgs
      sandbox = true
      sandbox-fallback = false
      CONF
      ${extraCommands}
    '';
    config.Env = [
      "PATH=/bin"
      "SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt"
    ];
  };
in
pkgs.runCommand "goblins-box-image" { nativeBuildInputs = [ pkgs.skopeo ]; } ''
  skopeo --insecure-policy --tmpdir "$TMPDIR" copy "docker-archive:${archive}" "oci:$out:latest"
''
