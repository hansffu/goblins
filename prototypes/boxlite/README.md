# BoxLite go/no-go check

Throwaway code for step 1 of the [BoxLite plan](../../docs/specs/BOXLITE-PLAN.org), which records the results.

```sh
nix build --impure -f prototypes/boxlite -o result-boxlite
result-boxlite/python/bin/python prototypes/boxlite/check.py             # on the host, about 40 s
result-boxlite/python/bin/python prototypes/boxlite/check.py --rehearse  # in a goblin: no jail, no read-only grants

# In a goblin: can a box reach the host's loopback, and does allow_net stop it?
env HOME=$(mktemp -d) PATH=$PWD/result-boxlite/coreutils/bin BOXLITE_RUNTIME_DIR=$(realpath result-boxlite/runtime) \
  result-boxlite/python/bin/python prototypes/boxlite/network.py
```

It needs `/dev/kvm`, user namespaces and access to Docker Hub for the `alpine:3.22` image. Run it as your normal user. Everything it creates is in `prototypes/boxlite/.run-*`, which it removes.

Two checks fail by design of BoxLite 0.17.4: it leaves out its seccomp filter when a box has a network.

- `runner.py` owns one box: it builds the shares in a private mount namespace and starts BoxLite with the jail on.
- `guest.sh` and `tunnel_server.py` run in the box.
- `check.py` starts the runners, does the checks and kills one of them.
- `network.py` stands alone, with the jail off, and prints what one open and one limited box can reach.
