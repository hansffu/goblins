# Shared by the native and ACP launchers. App Server accepts configuration
# overrides, but a named profile has to be expanded before startup.
{ pkgs, runtime, adapter }:
''
  # Native profile and -c configuration apply to the server, which creates
  # the threads. Preserve argument boundaries and literal shell text; never
  # eval configuration.
  server_overrides=()
  profile=
  thread=()
  launch_args=("$@")
  for ((i=0; i<''${#launch_args[@]}; i++)); do
    case "''${launch_args[i]}" in
      -c|--config|--enable|--disable|-p|--profile|--thread)
        option=''${launch_args[i]}
        if ((i+1 >= ''${#launch_args[@]})); then
          printf 'Goblins: %s needs a value.\n' "$option" >&2
          exit 2
        fi
        ((i+=1))
        case "$option" in
          -p|--profile) profile=''${launch_args[i]} ;;
          --thread) thread=(--thread "''${launch_args[i]}") ;;
          *) server_overrides+=("$option" "''${launch_args[i]}") ;;
        esac ;;
      --config=*|--enable=*|--disable=*|-c?*) server_overrides+=("''${launch_args[i]}") ;;
      --profile=*) profile=''${launch_args[i]#--profile=} ;;
      -p?*) profile=''${launch_args[i]#-p} ;;
      *)
        printf 'Goblins: %s is not a Codex server option (-c, --enable, --disable, -p).\n' "''${launch_args[i]}" >&2
        exit 2 ;;
    esac
  done
  export GOBLINS_CODEX_RUNTIME=${runtime}
  ${pkgs.coreutils}/bin/mkdir -m 700 "$GOBLINS_CODEX_RUNTIME"
  profile_overrides=()
  if [[ -n "$profile" ]]; then
    ${adapter}/bin/goblins-codex profile-args "$profile" >"$GOBLINS_CODEX_RUNTIME/profile-args"
    while IFS= read -r -d $'\0' argument; do profile_overrides+=(-c "$argument"); done <"$GOBLINS_CODEX_RUNTIME/profile-args"
    ${pkgs.coreutils}/bin/rm "$GOBLINS_CODEX_RUNTIME/profile-args"
  fi
''
