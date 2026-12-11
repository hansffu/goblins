# The plugin monitor: Claude Code turns each line into a notification that
# starts a turn at the next idle point, without touching the composer.
# goblins-claude decides when (and retries); each line names the message it
# is about, for the Goblins mod's row, never its body. It lives exactly as
# long as the watch, which ends when a newer launch of Claude starts its own.
exec goblins-claude watch
