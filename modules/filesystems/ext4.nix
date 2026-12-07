{
  config,
  pkgs,
  lib,
  ...
}:
let
  typed = import ./typed.nix { inherit lib; };
in
{
  options = {
    fileSystems = typed.block {
      fsType = "ext4";
      extra = {
        inherit (typed) discard;
        data = typed.opt (lib.types.enum [
          "journal"
          "ordered"
          "writeback"
        ]) "How file data is journalled. `null` is ext4's default, `ordered`.";
        commit = typed.opt lib.types.ints.positive "Seconds between journal commits. `null` is ext4's default, 5.";
        errors = typed.opt (lib.types.enum [
          "continue"
          "remount-ro"
          "panic"
        ]) "What to do on finding an error in the filesystem.";
      };
      toOptions =
        cfg:
        typed.flag "discard" cfg.discard
        ++ typed.valued "data" cfg.data
        ++ typed.valued "commit" cfg.commit
        ++ typed.valued "errors" cfg.errors;
    };

    boot.initrd.supportedFilesystems.ext4 = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to enable support for the `ext4` filesystem in the initial ramdisk.
        '';
      };

      packages = lib.mkOption {
        type = with lib.types; listOf package;
        default = [ ];
        description = ''
          Packages providing filesystem utilities for `ext4` in the initial ramdisk.
        '';
      };
    };

    boot.supportedFilesystems.ext4 = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to enable support for the `ext4` filesystem.
        '';
      };

      packages = lib.mkOption {
        type = with lib.types; listOf package;
        default = [ ];
        description = ''
          Packages providing filesystem utilities for `ext4`.
        '';
      };
    };
  };

  config = lib.mkIf config.boot.supportedFilesystems.ext4.enable {
    boot.initrd.availableKernelModules = lib.mkIf config.boot.initrd.supportedFilesystems.ext4.enable [
      "ext4"
    ];

    boot.supportedFilesystems.ext4.packages = [ pkgs.e2fsprogs ];
    boot.initrd.supportedFilesystems.ext4.packages = [ pkgs.e2fsprogs ];
  };
}
