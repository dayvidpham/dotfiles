{ config
, pkgs
, pkgs-stable
, pkgs-unstable
, strike
, lib
, osConfig
, ...
}@inputs:
let
  inherit (lib)
    mkDefault
    ;
in
rec {
  # Let Home Manager install and manage itself.
  programs.home-manager.enable = true;

  nix.gc = {
    automatic = true;
    dates = [ "weekly" ];
  };

  home.username = "minttea";
  home.homeDirectory = "/home/minttea";
  home.stateVersion = "23.11"; # Please read the comment before changing.

  # cursorTheme, GTK theme, ... (pointerCursor.enable lives in the theme module)
  CUSTOM.theme.enable = true;

  # Env vars
  home.sessionVariables = {
    EDITOR = "nvim";
    BROWSER = "firefox";
    DEFAULT_BROWSER = "firefox";
    GTK_DEFAULT_BROWSER = "firefox.desktop";
    MOZ_DBUS_REMOTE = "1";
  };

  # Additional PATH entries (login shell)
  home.sessionPath = [
    "$HOME/.local/share/pnpm/bin" # pnpm global binaries
    "$HOME/.bun/bin" # Bun global binaries (beads, etc.)
    "$HOME/pkgs/npm-global/bin" # npm prefix from CUSTOM.programs.nodejs
    "$HOME/.local/bin"
  ];

  # PATH entries for interactive shells
  programs.zsh.initContent = ''
    path+=("$HOME/.bun/bin")
  '';

  xdg.mimeApps = {
    enable = true;
    defaultApplications = {
      "x-scheme-handler/mailto" = "firefox.desktop";
      "x-scheme-handler/http" = "firefox.desktop";
      "x-scheme-handler/https" = "firefox.desktop";
      "x-scheme-handler/webcal" = "firefox.desktop";
      "x-scheme-handler/about" = "firefox.desktop";
      "x-scheme-handler/unknown" = "firefox.desktop";
      "x-scheme-handler/chrome" = "firefox.desktop";
      "x-scheme-handler/ftp" = "firefox.desktop";
      "x-scheme-handler/web+unknown" = "firefox.desktop";
      "x-scheme-handler/web+http" = "firefox.desktop";
      "x-scheme-handler/web+https" = "firefox.desktop";
      "text/html" = "firefox.desktop";
      "application/x-extension-htm" = "firefox.desktop";
      "application/x-extension-html" = "firefox.desktop";
      "application/x-extension-shtml" = "firefox.desktop";
      "application/xhtml+xml" = "firefox.desktop";
      "application/x-extension-xhtml" = "firefox.desktop";
      "application/x-extension-xht" = "firefox.desktop";
      "application/vnd.openxmlformats-officedocument.wordprocessingml.document" = "firefox.desktop";
      "application/pdf" = "firefox.desktop";
      "application/json" = "firefox.desktop";

      "inode/directory" = "dolphin.desktop";
      "image/*" = "imv.desktop";
      "image/png" = "imv.desktop";
    };
  };

  #####################
  # NOTE: Desktop Environment
  CUSTOM.services.kanshi.enable = true;

  # Clipboard history (records only if its listener runs)
  CUSTOM.services.clipse.enable = true;
  CUSTOM.services.easyeffects.enable = true;

  # NOTE: Hyprland
  CUSTOM.wayland.windowManager.hyprland = {
    enable = mkDefault false;
  };
  # NOTE: Sway, for remote desktop & waypipe
  CUSTOM.wayland.windowManager.sway = {
    enable = mkDefault false;
  };

  # Secret Service (org.freedesktop.secrets) backed by pass + gpg-agent,
  # replacing gnome-keyring-daemon + gcr-prompter. Patched to sync items from
  # ~/.password-store on lookup so physical niri's bus and remote-session's
  # private D-Bus stay in sync. Keep the default storePath (~/.password-store)
  # so D-Bus activation on the private bus matches the systemd unit.
  services.pass-secret-service = {
    enable = true;
    package = pkgs.callPackage ../../packages/pass-secret-service { };
  };

  # NOTE: niri, experimental
  CUSTOM.wayland.windowManager.niri.enable = true;


  #####################
  # NOTE: Custom scripts
  home.file."${config.xdg.binHome}/git-prmerge".source =
    config.lib.file.mkOutOfStoreSymlink
      /home/minttea/dotfiles/scripts/git-prmerge;

  # NOTE: General programs and packages
  home.packages = (with pkgs; [

    # Wayland stuff
    wdisplays # gui for display settings
    wl-clipboard # CLI clipboard utilities (wl-paste --watch, wl-copy --type)
    clipse # CLI clipboard manager
    grim # screenshot
    slurp # select region on screen
    swappy # draw on image, mostly for screenshots
    imv # image viewer
    qpwgraph # gui for audio
    brightnessctl # device light controller

    # Desktop
    kdePackages.dolphin
    kdePackages.qtsvg
    libreoffice

    # Agents
    beads
    dolt
    strike.packages.${pkgs.stdenv.hostPlatform.system}.default
    llm-agents.cursor-agent
    code-cursor-fhs

    # Utils
    pass # standard unix password manager (backs pass-secret-service)
    libsecret # secret-tool CLI for Freedesktop Secret Service
    mprocs # multi-processor manager TUI
    gh # GitHub CLI tool
    glab # GitLab CLI tool
    linear # Linear CLI tool
    tree # fs vis
    ranger # CLI file explorer
    kdePackages.okular # fully-featured pdf viewer
    jq # CLI json explorer
    fastfetch # C implmentation of neofetch
    haruna # mpv Qt/QML frontend for mpv
    vimiv-qt # image viewer with vim bindings
    dragon-drop # X/Wayland drag and drop
    steam-run-free # run things in steam's FHS env
    kdePackages.dolphin # file explorer
    scythe # self-rolled screenshotter
    qbittorrent # torrenting client
    glow # charmbracelet markdown reader
    tuicr # pr cli tool
    imagemagick # image conversion/manipulation (png -> jpg, resize, crop)
    python314Packages.huggingface-hub # hf CLI application

    # For SFU
    openfortivpn
    openfortivpn-webview-qt

    # Typical user applications
    google-chrome
    spotify
    discord
    zoom-us

    # Cloud
    oci-cli
    openssl

    # Notes -----
    #anytype # proj management/knowledge base
    zotero # ref/citation/bib manager
    #lorien # infinite canvas notes

    # Utils
    # 0.17.1 in nixpkgs-unstable points src at the skia tarball (bad hash),
    # so it fails in the vendor phase. Use the cached stable build instead.
    pkgs-stable.neovide # Rust-based native nvim text editor
    nix-search # Fast, indexed replacement for awful builtin `nix search`
  ])
  ++ (with pkgs-unstable; [
    # harnesses -------
    llm-agents.codex
    llm-agents.grok
    llm-agents.crush
    llm-agents.pi
    llm-agents.copilot-cli
    llm-agents.zcode
    llm-agents.dsh
    llm-agents.antigravity-hub
  ]);


  #########################
  # Programming Envs

  CUSTOM.programs.rEnv.enable = false; # disabled: electron_38 is EOL, see dayvidpham/rstudio-nix#1

  programs.direnv = {
    enable = true;
    enableZshIntegration = true;
    nix-direnv.enable = true;
  };

  xdg.configFile."direnv/direnv.toml".source =
    config.lib.file.mkOutOfStoreSymlink
      /home/minttea/dotfiles/users/minttea/direnv/direnv.toml;

  CUSTOM.programs.vscode.enable = true;

  # LLM Agents
  programs.bun.enable = true;
  CUSTOM.programs.opencode.enable = false;
  CUSTOM.programs.claude-code.enable = true;
  CUSTOM.programs.aura-config-sync.enable = true;
  CUSTOM.programs.aura-config-sync.packages.enable = false; # no aura-swarm
  CUSTOM.programs.aura-config-sync.harnesses.claude-code.agents.enable = false; # agents loaded via Claude Code plugin
  CUSTOM.programs.aura-config-sync.harnesses.opencode.agents.enable = false;
  CUSTOM.programs.aura-config-sync.harnesses.opencode.skills.enable = false;
  # Deployment 2026-10-13: project the generated OpenCode hooks payload
  # (pasture-hooks.ts with the [pasture:task-recovery] injection) into
  # ~/.config/opencode/plugins. Agents and skills cells stay disabled so the
  # existing ~/.config/opencode/agent files and skills symlink are preserved.
  CUSTOM.programs.aura-config-sync.harnesses.opencode.enable = true;
  CUSTOM.programs.aura-config-sync.harnesses.opencode.hooks.enable = false;

  programs.antigravity-cli.enable = true;
  programs.antigravity-cli.package = pkgs-unstable.llm-agents.antigravity-cli;

  #########################
  # General CLI tools

  CUSTOM.programs.ghostty.enable = true;
  CUSTOM.programs.tmux.enable = true;
  CUSTOM.programs.dictate.enable = true;
  CUSTOM.services.dictated.enable = true;
  # VAD trims silence but costs ~0.2s per clip; latency wins for dictation.
  CUSTOM.services.dictated.vad = false;

  # NOTE: Zsh setup
  # Manual setup: don't like how home-manager currently sets up zsh
  CUSTOM.programs.zsh.enable = true;
  programs.atuin = {
    enable = false;
    enableZshIntegration = false;
    settings = {
      style = "compact";
      inline_height = 30;
      enter_accept = false;
    };
  };
  programs.zoxide = {
    enable = true;
    enableZshIntegration = config.programs.zsh.enable;
  };
  programs.bat = {
    enable = true;
    extraPackages =
      let
        batPkgAttrs = lib.filterAttrs (key: val: lib.isType "package" val) pkgs.bat-extras;
        batPkgs = lib.mapAttrsToList (key: val: val) batPkgAttrs;
      in
      batPkgs;
  };
  programs.fzf = {
    enable = true;
    enableZshIntegration = config.programs.zsh.enable;
    colors = {
      "fg" = "#d0d0d0";
      "fg+" = "#d0d0d0";
      "bg" = "-1";
      "bg+" = "#262626";

      "hl" = "#5f87af";
      "hl+" = "#5fd7ff";
      "info" = "#afaf87";
      "marker" = "#80c9b8";

      "prompt" = "#80c9b8";
      "spinner" = "#9fffd9";
      "pointer" = "#e27739";
      "header" = "#87afaf";

      "border" = "#374142";
      "preview-scrollbar" = "#000000";
      "label" = "#aeaeae";
      "query" = "#d9d9d9";
    };
    defaultOptions = [
      "--border='rounded'"
      "--border-label='~ (fuzzy)'"
      "--border-label-pos='1'"
      "--preview-window='border-rounded'"
      "--prompt='> '"
      "--marker='>'"
      "--pointer='◆'"
      "--separator='─'"
      "--scrollbar='│'"
      "--info='right'"
      "--height '40%'"
    ];
  };
  programs.eza = {
    enable = true;
    enableZshIntegration = config.programs.zsh.enable;
    icons = "auto";
    colors = "always";
    extraOptions =
      [
        "--group-directories-first"
        "--header"
      ];
  };

  ##############################
  # General applications
  programs.imv.enable = true;
  programs.imv.package = pkgs.imv;
  xdg.desktopEntries.imv = {
    name = "imv";
    genericName = "Image Viewer";
    exec = "${programs.imv.package}/bin/imv";
    terminal = false;
    categories = [ "Graphics" "Viewer" ];
    mimeType = [ "image/*" ];
  };

  # CLI media player; installs the package and writes ~/.config/mpv/{mpv,input}.conf
  programs.mpv = {
    enable = true;
    config = {
      keep-open = "yes"; # pause on the last frame instead of closing
    };
    bindings = {
      RIGHT = "seek 3";
      LEFT = "seek -3";
    };
  };

  # PDF viewer; installs the package and writes ~/.config/zathura/zathurarc
  programs.zathura = {
    enable = true;
    options = {
      selection-clipboard = "clipboard";
    };
  };

  programs.firefox.enable = true;
  programs.firefox.package = pkgs-stable.firefox-bin;
  programs.firefox.configPath = "${config.xdg.configHome}/mozilla/firefox";

  programs.lazygit.enable = true;

  # SSH config

  home.file.".ssh/config".source = config.lib.file.mkOutOfStoreSymlink
    /home/minttea/dotfiles/users/minttea/ssh/config;

  # Pasture is installed outside Home Manager by the release installer:
  #   curl -fsSL https://raw.githubusercontent.com/dayvidpham/pasture/main/install.sh | bash
  # The installer owns ~/.local/bin/pasture and ~/.local/bin/pastured, the
  # daemon config at ~/.config/pasture/config.yaml, and the pastured user unit.
  # Upgrade with `pasture upgrade`, then restart the daemon:
  #   systemctl --user restart pastured
}
