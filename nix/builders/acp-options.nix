# The `acp` settings of an ACP goblin, as one file for goblins-acp.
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
    mcp-apps.enable = lib.mkEnableOption "MCP Apps from the servers that set apps.enable";
  };
  server = {
    options = {
      type = mkOption {
        type = types.enum [
          "stdio"
          "http"
        ];
      };
      command = mkOption {
        type = types.nullOr types.str;
        default = null;
      };
      args = mkOption {
        type = types.listOf types.str;
        default = [ ];
      };
      env = mkOption {
        type = types.attrsOf types.str;
        default = { };
      };
      url = mkOption {
        type = types.nullOr types.str;
        default = null;
      };
      headers = mkOption {
        type = types.attrsOf types.str;
        default = { };
      };
      apps.enable = mkOption {
        type = types.bool;
        default = false;
      };
    };
  };
  resolve =
    settings:
    (lib.evalModules {
      modules = [
        {
          options = shared // {
            mcpServers = mkOption {
              type = types.attrsOf (types.submodule server);
              default = { };
            };
          };
        }
        {
          _file = "acp";
          config = settings;
        }
      ];
    }).config;
  connection =
    name: server:
    assert lib.assertMsg (name != "goblins") "acp.mcpServers: the name goblins is reserved";
    if server.type == "stdio" then
      assert lib.assertMsg (
        server.command != null && server.url == null && server.headers == { }
      ) "acp.mcpServers.${name}: a stdio server takes command, args and env";
      {
        inherit (server) command args env;
      }
    else
      assert lib.assertMsg (
        server.url != null && server.command == null && server.args == [ ] && server.env == { }
      ) "acp.mcpServers.${name}: an http server takes url and headers";
      {
        inherit (server) url headers;
      };
in
{
  inherit shared;
  # Null when the goblin uses none of them.
  file =
    settings:
    let
      acp = resolve settings;
    in
    if !acp.render-html.enable && acp.mcpServers == { } then
      null
    else
      (pkgs.formats.json { }).generate "goblins-acp-mcp.json" {
        renderHtml = acp.render-html;
        servers = lib.mapAttrsToList (
          name: server:
          connection name server
          // {
            inherit name;
            inherit (server) type;
            apps = acp.mcp-apps.enable && server.apps.enable;
          }
        ) acp.mcpServers;
      };
}
