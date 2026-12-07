# typed filesystem entries: `fileSystems.<name>.<fsType> = { ... }`
#
# `device` is one string doing six jobs - a partition, a pseudo-filesystem's name, a bind source,
# a share, a dataset, a mapped device - and every consumer had to work out from its shape which
# one it was holding. A typed entry says so instead: the attribute is the filesystem type, and
# what it takes is what that type can be mounted from, plus the options which mean something to
# it, by name.
#
#   fileSystems."/nix".btrfs = { partition = "29ad721d-..."; subvolume = "@nix"; };
#   fileSystems."/".tmpfs = { size = "4G"; mode = "755"; };
#   fileSystems."/home/me/games".bind = "/data/games";
#
# Each filesystem module declares its own variant with the functions here - `options.fileSystems
# = typed.block { fsType = "ext4"; };` - so a module elsewhere can add one the same way. A variant lowers itself onto `device`, `fsType` and `options`, which
# stay the interface everything downstream reads - fstab, finix-init, fsck, the VM variant - so
# none of that has to know typed entries exist. The flat form still works, and the two are not
# mixed by accident: two variants on one entry both define `fsType`, which is a conflict.
#
# Block filesystems take a `partition` and nothing else. A PARTUUID is the one name for a
# partition which means the same partition on every boot; a device node is the order the disks
# were found in, and on a machine with two NVMe drives that order changes between boots.
{ lib }:
let
  # a declaration of `fileSystems` adding one optional attribute to every entry, which when set
  # defines the entry. Used as `options.fileSystems = typed.block { ... };` in a filesystem's own
  # module: declarations of an `attrsOf submodule` merge, so each module adds its own.
  variant =
    {
      name,
      type,
      description,
      lower,
    }:
    lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { config, ... }:
          {
            options.${name} = lib.mkOption {
              type = lib.types.nullOr type;
              default = null;
              inherit description;
            };

            config = lib.mkIf (config.${name} != null) (lower config.${name});
          }
        )
      );
    };

  # a list of mount options, or no definition at all - `options` is a non-empty list with a
  # default, and an empty definition would replace the default with nothing
  someOptions = opts: lib.mkIf (opts != [ ]) opts;

  partition = lib.mkOption {
    type = lib.types.strMatching "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}|[0-9A-Fa-f]{8}-[0-9A-Fa-f]{2}";
    example = "29ad721d-590e-42c4-86cb-6a21085b6795";
    description = ''
      The partition holding the filesystem, by its PARTUUID: the GPT entry's unique GUID, or
      `SSSSSSSS-PP` on an MBR disk. `lsblk -o NAME,PARTUUID,FSTYPE` lists them.

      The kernel and finix-init both resolve it by reading the partition table, so it works
      with or without an initrd, and it names the same partition on every boot.
    '';
  };
in
{
  inherit variant partition someOptions;

  # a filesystem on a partition: `partition`, plus whatever `extra` declares, which `toOptions`
  # turns into mount options
  block =
    {
      fsType,
      extra ? { },
      toOptions ? _: [ ],
    }:
    variant {
      name = fsType;
      description = ''
        A ${fsType} filesystem on a partition. Sets `fsType`, `device` and any mount options this
        type understands by name; anything else still goes in `options`.
      '';
      type = lib.types.submodule {
        options = {
          inherit partition;
        }
        // extra;
      };
      lower = cfg: {
        inherit fsType;
        device = "PARTUUID=${cfg.partition}";
        options = someOptions (toOptions cfg);
      };
    };

}
