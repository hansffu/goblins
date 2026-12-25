# Sets up a goblin's box, as root: Nix with the shared store paths, the goblin's
# user and its files. Arguments: UID, GID, home, the package with Goblins' client,
# the URL of the host's store or nothing, then each path to mount from the shared
# files.
set -eu
uid=$1 gid=$2 home=$3 client=$4 host_store=$5
shift 5

# Each path gets its own mount. An overlay above them does not work: virtiofs
# shows each as an automount, and overlayfs refuses to enter those.
for path in /.goblins/store/*; do
  target=/nix/store/${path##*/}
  if [ -L "$path" ]; then
    [ -L "$target" ] || cp -P "$path" "$target"
  elif [ ! -e "$target" ]; then
    if [ -d "$path" ]; then mkdir "$target"; else : > "$target"; fi
    mount --bind "$path" "$target"
  fi
done
nix-store --load-db < /.goblins/store/.registration

mkdir -p /dev/net /run/goblins /var/log
[ -e /dev/net/tun ] || mknod /dev/net/tun c 10 200
chmod 666 /dev/net/tun
ln -s "$client/bin" /run/goblins/bin

append /etc/passwd "agent:x:$uid:$gid::$home:/bin/sh"
append /etc/group "agent:x:$gid:"

# The image asks for ID maps in the box with this folder. This comes before the
# files below, which the goblin's user may be able to write to.
helpers=/usr/libexec/goblins
if [ -d "$helpers" ]; then
  keep_managed "$@"
  mkdir -p /usr/bin
  chown 0:0 / /etc /etc/passwd /etc/group /usr /usr/bin
  chmod go-w / /etc /etc/passwd /etc/group /usr /usr/bin
  for kind in uid gid; do
    ranges=/etc/sub$kind
    [ -e "$ranges" ] || : > "$ranges"
    start=$(subordinate_ids "$ranges" "$uid" /etc/passwd /etc/group)
    # By number, because the image may have another name for the same user.
    echo "$uid:$start:65536" >> "$ranges"
    chown 0:0 "$ranges"
    chmod 644 "$ranges"
    helper=/usr/bin/new${kind}map
    cp -T --remove-destination "$helpers/new${kind}map" "$helper"
    # In this order: a change of owner takes the set-user-ID bit away.
    chown 0:0 "$helper"
    chmod 4755 "$helper"
  done
fi

# Like mkdir -p, but what is new in the home belongs to the goblin's user.
make() {
  if [ -d "${1:-/}" ]; then return; fi
  make "${1%/*}"
  mkdir "$1"
  case $1/ in "$home"/*) chown "$uid:$gid" "$1" ;; esac
}
make "$home"
for path; do
  if [ -d "/.goblins/files$path" ]; then
    make "$path"
  else
    make "${path%/*}"
    [ -e "$path" ] || : > "$path"
  fi
  mount --bind "/.goblins/files$path" "$path"
done

# In the file itself, because a client that adds a cache sends the daemon its
# whole list. The file may be the host's, so a copy goes over it.
if [ -n "$host_store" ]; then
  conf=/etc/nix/nix.conf
  mkdir -p /etc/nix
  [ -e "$conf" ] || : > "$conf"
  {
    cat "$conf"
    printf '\nextra-substituters = %s\n' "$host_store"
  } > /run/goblins/nix.conf
  chmod 644 /run/goblins/nix.conf
  mount --bind /run/goblins/nix.conf "$conf"
fi

nix-daemon < /dev/null > /var/log/nix-daemon.log 2>&1 &
tries=0
until [ -S /nix/var/nix/daemon-socket/socket ]; do
  tries=$((tries + 1))
  if [ $tries = 100 ]; then
    echo "the box's Nix daemon did not start" >&2
    cat /var/log/nix-daemon.log >&2
    exit 1
  fi
  sleep 0.05
done
