{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.hardware.console;

  mkBinaryKeyMap =
    km:
    pkgs.runCommand "bkeymap"
      {
        nativeBuildInputs = [ pkgs.buildPackages.kbd ];
        preferLocalBuild = true;
      }
      ''
        loadkeys --bkeymap "${km}" >$out
      '';

  fontEnv = pkgs.buildEnv {
    name = "console-fonts";
    paths = [ pkgs.kbd ] ++ cfg.packages;
    pathsToLink = [
      "/share/consolefonts"
      "/share/kbd/consolefonts"
    ];
  };

  setfontCmd =
    if cfg.font == null then
      null
    else
      let
        fontArg = lib.escapeShellArg cfg.font;
        mapArg = lib.optionalString (
          cfg.keyMap != null
        ) " -m ${fontEnv}/share/consolefonts/${lib.escapeShellArg cfg.keyMap}.acm 2>/dev/null || true";
      in
      "${pkgs.kbd}/bin/setfont ${fontArg} -C /dev/console || ${pkgs.kbd}/bin/setfont ${fontEnv}/share/consolefonts/${fontArg} -C /dev/console${mapArg}";

  colorsScript = lib.optionalString (cfg.colors != [ ]) (
    let
      inherit (lib) imap0 concatStringsSep;
      esc = "\\033]P";
      entries = imap0 (i: c: "${esc}${lib.toHexString i}${c}") cfg.colors;
    in
    ''printf "${concatStringsSep "" entries}" > /dev/console''
  );

in
{
  options = {
    hardware.console = {
      enable = lib.mkOption {
        description = "Whether to configure the console at boot.";
        type = lib.types.bool;
        default = pkgs.stdenv.hostPlatform.isLinux;
        defaultText = lib.literalExpression "pkgs.stdenv.hostPlatform.isLinux";
      };

      setvesablank = lib.mkOption {
        description = "Turn VESA screen blanking on or off.";
        type = lib.types.bool;
        default = true;
      };

      keyMap = lib.mkOption {
        type = with lib.types; either str path;
        default = "us";
        description = ''
          The keyboard mapping table for the virtual consoles.
          This option may have no effect if hardware.console.binaryKeyMap is set.
        '';
      };

      binaryKeyMap = lib.mkOption {
        description = ''
          Binary keymap file.
          If unset then this is generated from the hardware.console.keyMap option.
        '';
        type = lib.types.path;
        default = mkBinaryKeyMap cfg.keyMap;
        defaultText = "Binary form of hardware.console.keyMap.";
      };

      font = lib.mkOption {
        type = with lib.types; nullOr str;
        default = null;
        example = "Lat2-Terminus16";
        description = ''
          The font to use for the virtual consoles.
          Set to null to use the kernel default.
          Must be available in kbd or one of the packages in
          hardware.console.packages.
        '';
      };

      packages = lib.mkOption {
        type = lib.types.listOf lib.types.package;
        default = [ ];
        description = ''
          Extra packages providing console fonts and keymaps
          (beyond the default kbd package).
        '';
      };

      earlySetup = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to set the font in the initrd. Useful if you want the
          right font before the system fully boots.
        '';
      };

      colors = lib.mkOption {
        type = with lib.types; listOf str;
        default = [ ];
        description = ''
          A list of 16 terminal color codes, in the format RRGGBB,
          to override the default terminal colors. For example,
          a Nord-like palette. Leave empty to use defaults.
        '';
        example = [
          "2E3440"
          "BF616A"
          "A3BE8C"
          "EBCB8B"
          "81A1C1"
          "B48EAD"
          "88C0D0"
          "E5E9F0"
          "4C566A"
          "BF616A"
          "A3BE8C"
          "EBCB8B"
          "81A1C1"
          "B48EAD"
          "8FBCBB"
          "ECEFF4"
        ];
      };
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ pkgs.kbd ] ++ cfg.packages;

    # Include binary keymap in the initramfs, and optionally the console font.
    boot.initrd.contents = [
      { source = cfg.binaryKeyMap; }
    ]
    ++ lib.optional (cfg.earlySetup && cfg.font != null) {
      source = "${fontEnv}/share/consolefonts/${cfg.font}";
      target = "/console-font";
    };

    providers.services.initrd.units = {
      loadkmap = {
        description = "load the console keymap";
        type.oneshot.command = "loadkmap < ${cfg.binaryKeyMap}";
      };

      setfont = {
        enable = cfg.earlySetup && cfg.font != null;
        description = "set the console font";
        type.oneshot.command = "${pkgs.kbd}/bin/setfont /console-font -C /dev/console 2>/dev/null || true";
      };
    };
  };

  imports = [
    ./console.providers.services.nix
    (lib.mkRenamedOptionModule [ "console" ] [ "hardware" "console" ])
  ];
}
