# Adds a line to a file, which may end without a newline. Arguments: file, line.
append() {
  # At the end of the file the last read leaves what has no newline after it.
  while IFS= read -r last; do :; done < "$1"
  [ -z "$last" ] || echo >> "$1"
  echo "$2" >> "$1"
}

# Refuses files of the goblin that would hide the accounts, ID ranges and
# helpers that Goblins sets up. Arguments: every path to mount on.
keep_managed() {
  for path; do
    for managed in /etc/passwd /etc/group /etc/subuid /etc/subgid /usr/bin/newuidmap /usr/bin/newgidmap; do
      case $managed/ in
        "$path"/*)
          echo "$path cannot be shared with this box, whose image has Goblins manage $managed" >&2
          return 1
          ;;
      esac
    done
  done
}
