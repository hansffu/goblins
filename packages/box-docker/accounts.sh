# shellcheck shell=bash
# Prints the first account, other than root and the user UID, that is in the
# group GID. Arguments: UID, GID, and the paths of passwd and group.
others_in_group() {
  local name id group members line
  # Names can repeat: the image may have its own "agent".
  local -A others=()
  while IFS=: read -r name _ id group _ || [ -n "$name" ]; do
    if [ "$id" = 0 ] || [ "$id" = "$1" ]; then continue; fi
    others[${name:-?}]=1
    if [ "$group" = "$2" ]; then
      echo "$name"
      return
    fi
  done < "$3"
  while IFS=: read -r line _ group members || [ -n "$line" ]; do
    [ "$group" = "$2" ] || continue
    for name in ${members//,/ }; do
      if [ -n "${others[$name]-}" ]; then
        echo "$name"
        return
      fi
    done
  done < "$4"
}
