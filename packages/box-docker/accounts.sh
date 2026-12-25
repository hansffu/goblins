# shellcheck shell=bash
# Prints the first account, other than root and the user UID, that is in the
# group GID. Arguments: UID, GID, and the paths of passwd and group.
others_in_group() {
  local name id group members line
  local -A ids=()
  while IFS=: read -r name _ id group _ || [ -n "$name" ]; do
    ids[${name:-?}]=$id
    if [ "$group" = "$2" ] && [ "$id" != 0 ] && [ "$id" != "$1" ]; then
      echo "$name"
      return
    fi
  done < "$3"
  while IFS=: read -r line _ group members || [ -n "$line" ]; do
    [ "$group" = "$2" ] || continue
    for name in ${members//,/ }; do
      id=${ids[$name]-}
      if [ -n "$id" ] && [ "$id" != 0 ] && [ "$id" != "$1" ]; then
        echo "$name"
        return
      fi
    done
  done < "$4"
}
