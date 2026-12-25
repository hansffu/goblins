# Prints the first of 65536 IDs that the goblin's user can map into a namespace.
# Arguments: the ranges given out already (/etc/subuid or /etc/subgid), the
# user's UID, /etc/passwd and /etc/group, both with the goblin's user.
subordinate_ids() {
  start=100000 before=
  # Moving past one ID or range can run into another that was read before it.
  while [ "$start" != "$before" ]; do
    before=$start names=:$2:
    # A user's fourth field is its group, which may have no line of its own.
    while IFS=: read -r name _ id group _; do
      [ "$id" != "$2" ] || names=$names$name:
      for id in "$id" "$group"; do
        case $id in '' | *[!0-9]*) continue ;; esac
        if [ "$id" -ge "$start" ] && [ "$id" -lt $((start + 65536)) ]; then
          start=$((id + 1))
        fi
      done
    done < "$3"
    while IFS=: read -r _ _ id _; do
      case $id in '' | *[!0-9]*) continue ;; esac
      if [ "$id" -ge "$start" ] && [ "$id" -lt $((start + 65536)) ]; then
        start=$((id + 1))
      fi
    done < "$4"
    while IFS=: read -r owner first count; do
      case $owner in '' | '#'*) continue ;; esac
      case $names in
        *:"$owner":*)
          echo "$1 already has a range for the goblin's user: $owner:$first:$count" >&2
          return 1
          ;;
      esac
      case $first:$count in
        :* | *: | *[!0-9:]* | *:*:*)
          echo "$1 has a line that is not NAME:START:COUNT: $owner:$first:$count" >&2
          return 1
          ;;
      esac
      if [ "$first" -lt $((start + 65536)) ] && [ $((first + count)) -gt "$start" ]; then
        start=$((first + count))
      fi
    done < "$1"
    # What the last read found without a newline after it.
    if [ -n "$owner" ]; then
      echo "$1 does not end with a newline" >&2
      return 1
    fi
  done
  # The last 32-bit ID means "none".
  if [ $((start + 65536)) -gt 4294967295 ]; then
    echo "$1, $3 and $4 leave no 65536 IDs in a row for the goblin's user" >&2
    return 1
  fi
  echo "$start"
}
