# Shared defaults and per-goblin overrides for HTML rendering.
{ pkgs }:
let
  inherit (pkgs) lib;
  inherit (lib) mkOption types;
  # Home Manager offers the same settings as defaults for every goblin.
  shared = {
    render-html = {
      enable = lib.mkEnableOption "the render_html tool, which shows HTML pages in ACP conversations";
      maxSize = mkOption {
        type = types.ints.positive;
        default = 5 * 1024 * 1024;
        description = "Largest HTML document that render_html accepts, in bytes.";
      };
    };
  };
  resolve =
    settings:
    (lib.evalModules {
      modules = [
        { options = shared; }
        {
          _file = "acp";
          config = settings;
        }
      ];
    }).config;
in
{
  inherit shared resolve;
}
