# a filesystem image, as the first partition of a GPT disk with a known PARTUUID
#
# With no initrd a block device is named by its PARTUUID and nothing else, so a test which boots
# that way needs a disk with a partition table rather than a bare filesystem on /dev/vda. The
# filesystem is built as before and copied in at 1MiB, the usual alignment, with 1MiB left at the
# end for the backup GPT.
#
#   rootImage = import ./lib/gpt-image.nix { inherit pkgs; } {
#     name = "finix-root.img";
#     filesystem = <a filesystem image>;
#     partuuid = "...";
#   };
{ pkgs }:
{
  name,
  filesystem,
  partuuid,
}:
pkgs.runCommand name
  {
    nativeBuildInputs = [
      pkgs.coreutils
      pkgs.gptfdisk
    ];
  }
  ''
    size=$(stat -c %s ${filesystem})
    sectors=$(( (size + 511) / 512 ))

    truncate -s $(( (2048 + sectors + 2048) * 512 )) $out
    sgdisk --clear \
      --new=1:2048:$(( 2048 + sectors - 1 )) \
      --partition-guid=1:${partuuid} \
      --change-name=1:finix \
      $out

    dd if=${filesystem} of=$out bs=1M seek=1 conv=notrunc,sparse status=none
  ''
