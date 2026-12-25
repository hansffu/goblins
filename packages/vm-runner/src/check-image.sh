# Checks the image contract in a fresh box, as root, before anything is shared
# or changed. Uses only the shell until it knows that the tools are there.
failed=0 builders=
missing() {
  echo "image contract: $1" >&2
  failed=1
}

for tool in cat chmod chown cp ln mkdir mknod mount sleep nix nix-daemon nix-store; do
  [ -x "/bin/$tool" ] || missing "/bin/$tool is missing"
done
# Links into the Nix store would make adding the goblin's user change the store.
for file in /etc/passwd /etc/group; do
  if [ -L "$file" ] || [ ! -f "$file" ]; then missing "$file must be a regular file"; fi
done
if [ -d /usr/libexec/goblins ]; then
  for file in /etc/subuid /etc/subgid; do
    if [ -L "$file" ] || { [ -e "$file" ] && [ ! -f "$file" ]; }; then
      missing "$file must be a regular file"
    fi
  done
  for folder in /etc /usr /usr/bin; do
    if [ -L "$folder" ]; then missing "$folder must be a folder, not a link"; fi
  done
  for tool in newuidmap newgidmap; do
    [ -x "/usr/libexec/goblins/$tool" ] || missing "/usr/libexec/goblins/$tool is missing"
  done
fi
while IFS=: read -r name _ _ members; do
  [ "$name" = nixbld ] && builders=$members
done 2> /dev/null < /etc/group
[ -n "$builders" ] || missing "the group nixbld has no members, so Nix cannot build"

if [ -x /bin/nix ]; then
  if registered=$(/bin/nix --offline --extra-experimental-features nix-command path-info --all); then
    for path in /nix/store/*; do
      case "
$registered
" in
        *"
$path
"*) ;;
        *) missing "$path is not registered in the image's Nix database" ;;
      esac
    done
  else
    missing "the Nix database cannot be read"
  fi
fi
exit $failed
