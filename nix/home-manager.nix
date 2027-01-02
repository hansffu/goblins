{ builders }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.programs.goblins;
  kinds = {
    generic = builders.mkGoblin;
    codex = builders.mkCodexGoblin;
    claude = builders.mkClaudeGoblin;
  };
  acpOptions = (import ./builders/acp-options.nix { inherit pkgs; }).shared;
  arguments =
    entry:
    removeAttrs entry [ "kind" ]
    // lib.optionalAttrs (entry.protocol or "terminal" == "acp") {
      acp = lib.recursiveUpdate cfg.acp (entry.acp or { });
    };
  # Preserve omitted arguments so each builder supplies its own defaults.
  goblin = types.submodule {
    freeformType = types.attrsOf types.anything;
    options.kind = mkOption {
      type = types.enum (builtins.attrNames kinds);
      default = "generic";
      description = "Select generic program, Codex or Claude Code defaults.";
    };
  };
in
{
  options.programs.goblins = {
    enable = lib.mkEnableOption "Goblins sandbox configurations";
    goblins = mkOption {
      type = types.attrsOf goblin;
      default = { };
      description = ''
        Named configurations for goblins run. Set kind to codex or claude for
        agent integration. Generic entries require pkg and binName. Remaining
        fields are the corresponding builder's arguments.
      '';
    };
    # Defaults for ACP goblins, which their own acp settings override.
    acp = acpOptions;
    scopes = mkOption {
      type = types.attrsOf (types.attrsOf types.anything);
      default = { };
      description = "Named scopes with the same fields as mkScope.";
    };
    editor.emacs = {
      enable = lib.mkEnableOption "opening sandbox files in the host's Emacs";
      command = mkOption {
        type = types.str;
        default = "emacsclient";
        description = "Host command for opening files in Emacs.";
      };
    };
    worktrees.directory = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Absolute or $HOME-relative Git worktree directory. Null disables worktrees.";
    };
    secrets.file = mkOption {
      # A string, since a path literal would copy the file to the Nix store.
      type = types.nullOr (types.strMatching "(/|\\$HOME/).+");
      default = null;
      example = "$HOME/dotfiles/goblins-secrets.toml.gpg";
      description = ''
        Absolute or $HOME-relative path of the GPG-encrypted secrets file,
        written to goblins/config.toml. Null uses goblins/secrets.toml.gpg in the
        configuration directory.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [ builders.host ];
    xdg.configFile."goblins/manifest.json".source = builders.mkGoblinsManifest {
      inherit (cfg) editor worktrees;
      scopes = lib.mapAttrs (_: builders.mkScope) cfg.scopes;
      goblins = lib.mapAttrs (_: entry: kinds.${entry.kind} (arguments entry)) cfg.goblins;
    };
    xdg.configFile."goblins/config.toml" = lib.mkIf (cfg.secrets.file != null) {
      source = (pkgs.formats.toml { }).generate "goblins-config.toml" {
        secrets = { inherit (cfg.secrets) file; };
      };
    };
  };
}
