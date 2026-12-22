---
name: goblins-secrets
description: Use when a command needs a token, password or other credential in this Goblins sandbox, for example to push to GitHub, use gh or publish a package, or when one fails for lack of a login. Run it with goblin-secret run.
---

The human can give this goblin secrets, each under an environment variable name. They are not in your environment: fetch them for the one command that needs them.

```sh
goblin-secret list                              # variables and secret names, never values
goblin-secret run GH_TOKEN -- gh pr create      # the variable is set for this command only
goblin-secret run GH_TOKEN NPM_TOKEN -- ./release.sh
```

Name only the variables the command needs. `goblin-secret run --all` gives it every one; avoid that for commands that run third-party code. `run` exits with the command's status. If a secret cannot be fetched, the command does not run and the error says why.

The shell expands `$GH_TOKEN` before `run` sets it. When the command needs the value somewhere else, let an inner shell expand it, but never into a program's arguments, which other processes can read. Give `curl` a header on standard input: `goblin-secret run API_KEY -- sh -c 'printf "Authorization: Bearer %s" "$API_KEY" | curl -H @- https://api.example.com'`.

A fetch can wait while GPG asks the human for a passphrase. If it fails because GPG is locked or a secret is not approved, tell the human what the error says and continue with other work.

`goblin-secret get VARIABLE` prints the value, for the few cases `run` cannot cover, such as giving it another name: `OTHER_NAME=$(goblin-secret get GH_TOKEN) ./script.sh`. Never run it bare: that puts the value in this conversation. If `get` fails there, the shell still runs the command, with an empty variable.

Do not print a value, write it to a file or pass it to another goblin.
