# Adds a line to a file, which may end without a newline. Arguments: file, line.
append() {
  # At the end of the file the last read leaves what has no newline after it.
  while IFS= read -r last; do :; done < "$1"
  [ -z "$last" ] || echo >> "$1"
  echo "$2" >> "$1"
}
