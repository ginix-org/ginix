# Mounts the `fileSystems` not mounted before init, with `mount -a` on the generated fstab. It skips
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
    providers.services.units.mount-filesystems = {
      description = "mount the remaining filesystems";
      # X-mount.mkdir: create missing mount points, as systemd's mount units do. On a tmpfs
      # root nothing else makes them, and `mount -a` would skip the entry with an error.
      type.oneshot.command = "${lib.getExe' pkgs.util-linux "mount"} -a -T ${config.system.build.fstabFile} -o X-mount.mkdir";
    };
  };
}
