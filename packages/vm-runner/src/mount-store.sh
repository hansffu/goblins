# The default image has the agent's dynamic loader and libraries. A custom
# image may need to mount them first using its own tools.
mount_store() {
  if [ -x "$1" ]; then
    if "$1" --mount-store; then
      return 0
    else
      # 126/127 mean the shell or loader could not run the agent. An
      # actual setup failure returns 1 and must stop the boot.
      status=$?
      case $status in 126|127) ;; *) return "$status" ;; esac
    fi
  fi
  for path in "$2"/*; do
    target=$3/${path##*/}
    if [ -L "$path" ]; then
      [ -L "$target" ] || cp -P "$path" "$target"
    elif [ ! -e "$target" ]; then
      if [ -d "$path" ]; then mkdir "$target"; else : > "$target"; fi
      mount --bind "$path" "$target"
    fi
  done
}
