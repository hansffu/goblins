{ builders }:
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  cfg = config.programs.goblins;
  kinds = {
    generic = builders.mkGoblin;
    codex = builders.mkCodexGoblin;
    claude = builders.mkClaudeGoblin;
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
    package = mkOption {
      type = types.package;
      default = builders.host;
      defaultText = lib.literalExpression "goblins.packages.x86_64-linux.goblins";
      description = "Standalone Goblins CLI to install.";
    };
    goblins = mkOption {
      type = types.attrsOf goblin;
      default = { };
      description = ''
        Named configurations for goblins run. Set kind to codex or claude for
        agent integration. Generic entries require pkg and binName. Remaining
        fields are the corresponding builder's arguments.
      '';
    };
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
  };

  config = lib.mkIf cfg.enable {
    home.packages = [ cfg.package ];
    xdg.configFile."goblins/manifest.json".source = builders.mkGoblinsManifest {
      inherit (cfg) editor worktrees;
      scopes = lib.mapAttrs (_: builders.mkScope) cfg.scopes;
      goblins = lib.mapAttrs (_: entry: kinds.${entry.kind} (removeAttrs entry [ "kind" ])) cfg.goblins;
    };
  };
}
