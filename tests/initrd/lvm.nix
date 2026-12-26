# A logical volume activated in the initrd.
{
  pkgs,
  lib,
  backend,
  initrd ? null,
  row ? backend,
  ...
}:
let
  # vmTools, with device-mapper: LVM cannot be set up on a plain file
  vmTools = pkgs.vmTools.override {
    rootModules = [
      "virtio_pci"
      "virtio_mmio"
      "virtio_blk"
      "virtio_balloon"
      "virtio_rng"
      "ext4"
      "virtiofs"
      "crc32c"
      "dm_mod"
    ];
  };

  image = vmTools.runInLinuxVM (
    pkgs.runCommand "lvm-image"
      {
        nativeBuildInputs = [
          pkgs.lvm2
          pkgs.e2fsprogs
        ];
        preVM = ''
          mkdir $out
          diskImage=$out/disk.img
          ${vmTools.qemu}/bin/qemu-img create -f raw $diskImage 128M
        '';
      }
      ''
        mkdir -p /run/lock/lvm
        lvm() { command lvm "$@" --config 'activation { udev_sync = 0 udev_rules = 0 }'; }
        lvm pvcreate /dev/vda
        lvm vgcreate vg /dev/vda
        lvm lvcreate -L 32M -n data vg
        mkfs.ext4 -q /dev/vg/data
        lvm vgchange -an vg
      ''
  );
in
{
  name = "initrd.lvm-${row}";

  nodes.machine = {
    imports = [ (import ./machine.nix { inherit backend initrd; }) ];
    virtualisation.qemu.rootImage = "${image}/disk.img";

    fileSystems."vg" = {
      device = "/dev/vda";
      fsType = "lvm";
      neededForBoot = true;
    };

    fileSystems."/data" = {
      device = "/dev/vg/data";
      fsType = "ext4";
      neededForBoot = true;
    };
  };

  testScript = ''
    machine.start()

    with subtest("the logical volume is mounted"):
        machine.succeed("mountpoint -q /data")
        machine.succeed("test -e /data/lost+found")

    machine.shutdown()
  '';
}
