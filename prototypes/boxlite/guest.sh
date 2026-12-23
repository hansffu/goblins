#!/bin/sh
# Runs in the box as root: Nix with a writable store beside the shared paths, the
# goblin's user, and the tunnel test server. Arguments: guest tools, UID, GID.
set -eu
tools=$1 uid=$2 gid=$3

mkdir -p /nix/store /nix/var/nix /etc/nix /dev/net /home/dev
# Each path gets its own mount. An overlay above /host-store does not work: each
# path is a mount on the host, which virtiofs shows as an automount here, and
# overlayfs refuses to enter those.
for path in /host-store/*; do
  target=/nix/store/${path##*/}
  if [ -d "$path" ]; then mkdir "$target"; else : > "$target"; fi
  mount --bind "$path" "$target"
done
chown root:root /nix/store
chmod 1775 /nix/store
[ -e /dev/net/tun ] || mknod /dev/net/tun c 10 200
chmod 666 /dev/net/tun

echo "dev:x:$uid:$gid::/home/dev:/bin/sh" >> /etc/passwd
grep -q "^[^:]*:[^:]*:$gid:" /etc/group || echo "dev:x:$gid:" >> /etc/group
members=
for i in 1 2 3 4; do
  echo "nixbld$i:x:$((30000 + i)):30000::/var/empty:/bin/false" >> /etc/passwd
  members=$members${members:+,}nixbld$i
done
echo "nixbld:x:30000:$members" >> /etc/group
chown "$uid:$gid" /home/dev

cat > /etc/nix/nix.conf <<CONF
build-users-group = nixbld
sandbox = true
sandbox-fallback = false
substituters =
experimental-features = nix-command flakes
CONF
"$tools/bin/nix-store" --load-db < /share/registration/registration
"$tools/bin/nix-daemon" > /var/log/nix-daemon.log 2>&1 &
"$tools/bin/python3" /share/registration/tunnel_server.py > /var/log/tunnel.log 2>&1 &
for _ in $(seq 50); do
  [ -S /nix/var/nix/daemon-socket/socket ] && nc -z 127.0.0.1 7000 && exit 0
  sleep 0.1
done
echo "the guest's services did not start" >&2
cat /var/log/nix-daemon.log /var/log/tunnel.log >&2
exit 1
