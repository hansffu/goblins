# Starts Docker in a box, as root, once the box is set up. Arguments: the UID and
# GID of the goblin's user. Its exit code says what became of it, and
# libs/supervisor/src/session/boxlite.rs has the words for the user:
# Only 10, 11 and 12 promise a log.
#   0  Docker answers the goblin's user
#   10 the user's group has other members, who would get root through the socket
#   11 the daemon ended
#   12 the daemon did not answer in time; it may still do so
# Any other code: something here failed.
uid=$1 gid=$2
sockets=/run/goblins/docker
logs=/run/goblins/docker-log
log=$logs/dockerd.log
ended=/run/goblins/docker-ended

# The log is for the goblin's user alone, also when the group is shared. Only
# root can replace it. No file grant can be below /run, so it is never shared.
mkdir -m 711 "$logs"
new_log() {
  (umask 077 && : > "$log")
  chown "$uid" "$log"
}
new_log

other=$(others_in_group "$uid" "$gid" /etc/passwd /etc/group)
if [ -n "$other" ]; then
  echo "Docker was not started: $other is also in the group $gid of the goblin's user" >> "$log"
  exit 10
fi

# The daemon creates the socket for root and this group, with mode 660.
mkdir -m 750 "$sockets"
chgrp "$gid" "$sockets"

# Keeps the last 5 to 10 MB. Unbuffered, for whoever reads it after a failure.
keep_log() {
  while stdbuf -o0 head -c 5000000 >> "$log" && [ "$(stat -c %s "$log")" -ge 5000000 ]; do
    mv -f "$log" "$log.1"
    new_log
  done
}
daemon() {
  {
    code=0
    env -i PATH=/bin HOME=/root SSL_CERT_FILE="$CERTIFICATES" "$DOCKERD" --config-file "$SETTINGS" \
      --host "unix://$sockets/docker.sock" --group "$gid" || code=$?
    echo "dockerd ended with exit code $code"
    : > "$ended"
  } 2>&1 | keep_log
}
cd /
daemon < /dev/null > /dev/null 2>&1 &

end=$((SECONDS + SECONDS_TO_WAIT))
while left=$((end - SECONDS)) && [ $left -gt 0 ]; do
  # A daemon that takes the connection may still not answer.
  if setpriv --reuid "$uid" --regid "$gid" --clear-groups timeout $((left < 5 ? left : 5)) \
    env -i "$CLIENT" --host "unix://$sockets/docker.sock" version > /dev/null 2>&1; then
    exit 0
  fi
  if [ -e "$ended" ]; then exit 11; fi
  sleep 0.1
done
exit 12
