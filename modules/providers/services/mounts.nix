# Mounts the `fileSystems` not mounted before init, with `mount -a` on /etc/fstab. It skips
# what is already mounted, so it is safe where the init mounts some itself.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.providers.services;
in
{
  options.providers.services.mountFilesystems = lib.mkOption {
    type = lib.types.bool;
    default = true;

    description = ''
      Whether to mount the remaining {option}`fileSystems` at boot, as the `mount-filesystems`
      unit.

      An implementation that mounts them itself may turn this off. Leaving it on is harmless.
    '';
  };

  config = lib.mkIf cfg.mountFilesystems {
    # Missing mount points are created: on a tmpfs root nothing else makes them.
    system.commands.mountAll = {
      linux = "${lib.getExe' pkgs.util-linux "mount"} -a -o X-mount.mkdir";
      freebsd = pkgs.writeShellScript "mount-all" ''
        ${lib.getExe' pkgs.coreutils "mkdir"} -p ${
          lib.escapeShellArgs (map (fs: fs.mountPoint) (lib.attrValues config.fileSystems))
        }
        exec ${lib.getExe' pkgs.freebsd.mount "mount"} -a
      '';
    };

    providers.services.units.mount-filesystems = {
      description = "mount the remaining filesystems";
      type.oneshot.command = config.system.run.mountAll;
    };
  };
}
