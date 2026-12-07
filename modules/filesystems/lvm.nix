{
  config,
  pkgs,
  lib,
  utils,
  ...
}:
let
  typed = import ./typed.nix { inherit lib; };
in
{
  options = {
    fileSystems = typed.variant {
      name = "lvm";
      description = "An LVM physical volume on a partition, activated in the initrd.";
      type = lib.types.submodule { options = { inherit (typed) partition; }; };
      lower = cfg: {
        fsType = "lvm";
        device = "PARTUUID=${lib.toLower cfg.partition}";
      };
    };

    boot.initrd.supportedFilesystems.lvm = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to enable LVM support in the initial ramdisk.
        '';
      };

      packages = lib.mkOption {
        type = with lib.types; listOf package;
        default = [ pkgs.lvm2 ];
        description = ''
          Packages providing LVM utilities in the initial ramdisk.
        '';
      };
    };

    boot.supportedFilesystems.lvm = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to enable LVM support.
        '';
      };

      packages = lib.mkOption {
        type = with lib.types; listOf package;
        default = [ pkgs.lvm2 ];
        description = ''
          Packages providing lvm utilities.
        '';
      };
    };
  };

  config = lib.mkMerge [
    (lib.mkIf config.boot.supportedFilesystems.lvm.enable {
      boot.kernelModules = [ "dm_mod" ];
    })

    (lib.mkIf config.boot.initrd.supportedFilesystems.lvm.enable {
      boot.initrd.kernelModules = [ "dm_mod" ];

      boot.initrd.finit.tasks.lvm = {
        conditions = map (fs: "task/${utils.waitDevTask fs.device}/success") (
          lib.filter (fs: fs.fsType == "lvm") (lib.attrValues config.fileSystems)
        );

        script = ''
          lvm vgchange -ay --noudevsync
          dmsetup mknodes
        '';
      };
    })
  ];
}
