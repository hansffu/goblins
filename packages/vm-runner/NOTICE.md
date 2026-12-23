# Licences of the BoxLite runtime

The programs in this package come from the release `v0.17.4` of BoxLite. Nix fetches them from there, and changes only the interpreter and library path of `bwrap`, `debugfs` and `mke2fs`, so that they run on NixOS. The licence texts are beside this file.

| Files | Component | Licence | Source it was built from |
|---|---|---|---|
| `boxlite-shim`, `boxlite-guest` | BoxLite 0.17.4 | Apache-2.0, with BSD-3-Clause parts (`boxlite/`) | <https://github.com/boxlite-ai/boxlite/tree/a5002debdb2d0a0ac82a0cb8117b24aef0128225> |
| in `boxlite-shim` | libkrun | Apache-2.0 (`libkrun/`) | <https://github.com/boxlite-ai/libkrun/tree/a66775ca9f93a2662031c366a6c5d7b9da0e3bc3> |
| in `boxlite-shim` | gVisor TAP vsock and other Go modules | Apache-2.0, MIT and BSD | `src/deps/libgvproxy-sys/gvproxy-bridge/go.mod` in BoxLite's source |
| in `boxlite-shim` | glibc, linked statically | LGPL-2.1-or-later | <https://sourceware.org/glibc/>; BoxLite's source and build scripts allow linking it again |
| `libkrunfw.so.5` | libkrunfw 5.4.0 | LGPL-2.1-only (`libkrunfw/`) | <https://github.com/boxlite-ai/libkrunfw/tree/e0647fa7a3932c4570fb2c0fd483b9f7a382ebdd> |
| in `libkrunfw.so.5` | Linux 6.12.87, the guest's kernel | GPL-2.0-only (`libkrunfw/`) | <https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.12.87.tar.xz>, with the patches and `config-libkrunfw_x86_64` in libkrunfw's source |
| `bwrap` | Bubblewrap | LGPL-2.0-or-later (`bubblewrap/`) | <https://github.com/containers/bubblewrap/tree/9ca3b05ec787acfb4b17bed37db5719fa777834f> |
| `.mke2fs`, `debugfs`, `guest-mke2fs`, `guest-resize2fs` | e2fsprogs | GPL-2.0, with LGPL-2.0, BSD and MIT libraries (`e2fsprogs/`) | <https://github.com/tytso/e2fsprogs/tree/da631e117dcf8797bfda0f48bdaa05ac0fbcf7af> |

BoxLite's release does not list the Rust crates and Go modules in its programs. The `Cargo.lock` and `go.sum` files in its source do.

The default image is built from the nixpkgs revision in Goblins' `flake.lock`, which names the source of every program in it.
