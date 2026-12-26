{ helper }:
# ADR 0021 phase 0. Only this fixture has the experimental probe socket.
helper.overrideAttrs (old: {
  postPatch = old.postPatch + ''
    cp ${./prototype.rs} packages/mount-helper/src/prototype.rs
    patch -p1 < ${./helper.patch}
  '';
})
