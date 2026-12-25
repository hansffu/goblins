# Prints the first of 65536 IDs that the goblin's user can map into a namespace.
# Arguments: the accounts (/etc/passwd or /etc/group, with the goblin's user),
# the ranges given out already (/etc/subuid or /etc/subgid) and the user's UID.
subordinate_ids() {
  start=100000 before=
  # Moving past one ID or range can run into another that was read before it.
  while [ "$start" != "$before" ]; do
    before=$start
    while IFS=: read -r _ _ id _; do
      case $id in '' | *[!0-9]*) continue ;; esac
      if [ "$id" -ge "$start" ] && [ "$id" -lt $((start + 65536)) ]; then
        start=$((id + 1))
      fi
    done < "$1"
    while IFS=: read -r owner first count; do
      case $owner in
        '' | '#'*) continue ;;
        agent | "$3")
          echo "$2 already has a range for the goblin's user: $owner:$first:$count" >&2
          return 1
          ;;
      esac
      case $first:$count in
        :* | *: | *[!0-9:]* | *:*:*)
          echo "$2 has a line that is not NAME:START:COUNT: $owner:$first:$count" >&2
          return 1
          ;;
      esac
      if [ "$first" -lt $((start + 65536)) ] && [ $((first + count)) -gt "$start" ]; then
        start=$((first + count))
      fi
    done < "$2"
  done
  # The last 32-bit ID means "none".
  if [ $((start + 65536)) -gt 4294967295 ]; then
    echo "$1 and $2 leave no 65536 IDs in a row for the goblin's user" >&2
    return 1
  fi
  echo "$start"
}
