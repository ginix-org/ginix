# overlayfs
#
# Needs no userspace tools - the kernel does the whole job - but it is built as a module rather
# than into the kernel, so the initrd has to be told to load it. Declaring the filesystem as
# supported is not enough on its own: without the module, `mount -t overlay` fails, and where
# the overlay is /nix/store that means the initrd finds no stage 2 init to switch into and the
# machine reboots in a loop rather than reporting anything.
#
# `enable` defaults to false and is turned on by modules/boot/initrd.nix for any fsType which a
# neededForBoot filesystem actually uses - so declaring an overlay is what pulls the module in,
# and a machine with no overlay carries nothing extra.
{ config, lib, ... }:
let
  typed = import ./typed.nix { inherit lib; };
in
{
  options = {
    fileSystems = typed.variant {
      name = "overlay";
      description = ''
        An overlay: `lower` directories, topmost first, with an optional writable `upper` and its
        `work` directory, which go together. Each is mounted before the overlay is.
      '';
      type = lib.types.submodule {
        options = {
          lower = lib.mkOption {
            type = with lib.types; nonEmptyListOf str;
            description = "The read-only layers, topmost first.";
          };
          upper = typed.opt lib.types.str "The writable layer. `null` makes the overlay read-only.";
          work = typed.opt lib.types.str "An empty directory on the same filesystem as `upper`.";
        };
      };
      # the check sits in a value, so that the attribute names do not depend on the entry
      lower = cfg: {
        fsType = "overlay";
        device =
          if (cfg.upper == null) != (cfg.work == null) then
            throw "fileSystems.<name>.overlay: `upper` and `work` go together"
          else
            "overlay";
        options = [
          "lowerdir=${lib.concatStringsSep ":" cfg.lower}"
        ]
        ++ lib.optionals (cfg.upper != null) [
          "upperdir=${cfg.upper}"
          "workdir=${cfg.work}"
        ];
        depends =
          cfg.lower
          ++ lib.optionals (cfg.upper != null) [
            cfg.upper
            cfg.work
          ];
      };
    };

    boot.initrd.supportedFilesystems.overlay = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to enable support for the `overlay` filesystem in the initial ramdisk.
        '';
      };
    };

    boot.supportedFilesystems.overlay = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to enable support for the `overlay` filesystem.
        '';
      };
    };
  };

  config = {
    boot.initrd.kernelModules = lib.mkIf config.boot.initrd.supportedFilesystems.overlay.enable [
      "overlay"
    ];

    boot.kernelModules = lib.mkIf config.boot.supportedFilesystems.overlay.enable [ "overlay" ];
  };
}
