{
  config,
  lib,
  pkgs,
  ...
}:

let
  json = pkgs.formats.json { };
  cfg = config.programs.opencode;
in
{
  # OpenCode — the fleet-wide agent config (was ~/.config/opencode, hand-
  # maintained on zen3-nixos). This module is imported by users/cjdell/home.nix
  # (every home-manager host) and by hosts/grafton-router/home-manager.nix, so
  # every machine the flake manages gets the same config.
  #
  # What lives here vs. what does NOT:
  #
  #   - opencode.json  -> programs.opencode.settings (the pinned home-manager
  #     ships a programs.opencode module; it adds the $schema line itself).
  #   - cli.json       -> xdg.configFile below. This is the *v2* TUI settings
  #     file; home-manager's module still writes the v1-era tui.json, so this
  #     one is written by hand.
  #   - plugins/       -> xdg.configFile (the module has no plugins option;
  #     opencode auto-loads *.ts from the config dir's plugins/ folder).
  #   - skills/        -> programs.opencode.skills (directory form: symlinked
  #     whole). The 13 Brave-search skills live in ./opencode/skills.
  #   - service.json, package.json, bun.lock, node_modules, .gitignore are
  #     opencode-generated local state (service.json even holds a password) —
  #     deliberately NOT managed; opencode (re)creates them next to the
  #     symlinks.
  #   - opencode.jsonc was the stale v1 config (pointed at the retired
  #     llama-swap router) and is not reproduced.
  #
  # The BINARY stays installer-managed (~/.opencode/bin, v2 line, self-
  # updating): nixpkgs only carries opencode 1.18.x (v1), which would be a
  # downgrade and ignores cli.json — hence package = null.
  #
  # Secrets: the brave MCP server reads its key from BRAVE_API_KEY_FILE, whose
  # path is the `programs.opencode.braveApiKeyFile` option. The default is
  # /run/secrets/brave_api_key — a sops secret declared in common/sops.nix (and
  # the router's own sops.nix), mode 0440 root:wheel. On hosts without sops the
  # file does not exist and the brave MCP server fails to start there (e.g.
  # rocketlakelatitude, 3d-printer-server); such a host can also override the
  # option with a locally-installed 0600 key file instead.
  #
  # force = true below takes over the previously hand-maintained files:
  # home-manager moves any existing file/dir aside as <name>.backup-<n> and
  # links the store version. From now on, edit THIS file, not ~/.config/opencode.

  options.programs.opencode.braveApiKeyFile = lib.mkOption {
    type = lib.types.str;
    default = "/run/secrets/brave_api_key";
    description = ''
      Path of the file holding the Brave Search API key, passed to the
      brave-search MCP server as BRAVE_API_KEY_FILE. The sops path is the
      default because every sops host decrypts it there; sops-less hosts
      override this with a locally-installed key file.
    '';
  };

  config = {
    programs.opencode = {
      enable = true;
      package = null;

      settings = {
        mcp = {
          brave-search = {
            type = "local";
            command = [
              "npx"
              "-y"
              "@brave/brave-search-mcp-server"
              "--transport"
              "stdio"
            ];
            enabled = true;
            environment.BRAVE_API_KEY_FILE = cfg.braveApiKeyFile;
          };
          # NB: v2 accepts both `mcp.<name>` and `mcp.servers.<name>`; the
          # nesting below mirrors the hand-written file this replaced.
          servers.recallium = {
            type = "remote";
            url = "https://recallium-mcp.ai.chrisdell.info/";
          };
        };

        # Radiance's Pixtral tower accepts square images through 896 pixels and
        # rejects larger ones with HTTP 400. Normalize new attachments/read-tool
        # images to that boundary; the plugin also replaces bad historical
        # payloads with a note instead of aborting the model request.
        media.image = {
          auto_resize = true;
          max_width = 896;
          max_height = 896;
        };

        agent = {
          # The hidden `title` agent fires a second request per new session
          # against the same single-slot Strata engine — disabled outright.
          title.disable = true;
          general = {
            mode = "subagent";
            max = 1;
          };
        };

        # NB: no provider.* blocks here on purpose. The auto-context plugin
        # (xdg.configFile below) is a single unified dynamic-provider plugin: it
        # is given a LIST of OpenAI-compatible servers and registers every model
        # each one advertises — ID, real context window from meta.n_ctx,
        # modalities — read live from each server's /v1/models, nothing
        # hardcoded. There are no per-endpoint plugin files; adding an endpoint
        # is one entry in the plugin's SERVERS list. The local strata lane is the
        # catalog default (with a stable alias, qwen3.8-flash-next-ud-iq4-xs, that
        # always tracks the loaded model); leighhack (https://llm.leighhack.org/v1,
        # bearer key from the sops secret /run/secrets/leighhack_api_key) is an
        # additional selectable provider that never becomes the default. Server-
        # side model swaps need no config edits and no rebuild. Matches the Mac
        # setup, whose opencode.json likewise has no provider block.
      };

      skills = ./opencode/skills;
    };

    xdg.configFile = {
      # v2 TUI settings (the file the hand-written config had).
      "opencode/cli.json" = {
        source = json.generate "opencode-cli.json" {
          "$schema" = "https://opencode.ai/v2/cli.json";
          diffs.wrap = "word";
          session = {
            sidebar = "hide";
            scrollbar = false;
            thinking = "show";
            permissions = "autoaccept";
          };
          animations = true;
        };
        force = true;
      };

      # The auto-context plugin is the fleet's single unified dynamic-provider
      # plugin: given a list of OpenAI-compatible servers it registers every
      # model each advertises (context window + modalities read live from each
      # server's /v1/models), with the strata lane as the catalog default — see
      # the file's header comment and its SERVERS list. opencode auto-loads *.ts
      # from plugins/, so no `plugins` entry in settings is needed; defaults
      # suffice.
      "opencode/plugins" = {
        source = ./opencode/plugins;
        recursive = true;
        force = true;
      };

      # Take over the entries programs.opencode writes as well.
      "opencode/opencode.json".force = true;
      "opencode/skills".force = true;
    };
  };
}
