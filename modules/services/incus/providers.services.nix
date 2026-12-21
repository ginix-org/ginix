# services.incus as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.incus;
in
{
  config = lib.mkIfKernel config "services.incus" [ "linux" ] {
    providers.services.units.incusd = {
      description = "incus container hypervisor";

      # the firewall, if any: incus sets up bridges
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "nftables"
      ];

      # time to stop the guests
      type.service.stopTimeout = 30;

      type.service.command = pkgs.writeShellApplication {
        name = "incusd";
        runtimeEnv = {
          INCUS_USBIDS_PATH = "${pkgs.hwdata}/share/hwdata/usb.ids";
        };
        runtimeInputs = with pkgs; [
          cfg.package

          qemu_kvm

          acl
          attr
          bash
          btrfs-progs
          cdrkit
          config.programs.coreutils.package
          criu
          dnsmasq
          e2fsprogs
          findutils
          getent
          gnugrep
          gnused
          gnutar
          gptfdisk
          gzip
          iproute2
          iptables
          iw
          kmod
          libnvidia-container
          libxfs
          lvm2
          lxcfs
          nftables
          qemu-utils
          qemu_kvm
          rsync
          squashfs-tools-ng
          squashfsTools
          sshfs
          swtpm
          thin-provisioning-tools
          util-linux
          virtiofsd
          xdelta
          xz

          zfs
        ];

        # resource limits, as in nixpkgs' incus module:
        # https://github.com/NixOS/nixpkgs/blob/92e1950ebadc72d89e7da09dd54f815c454cec0e/nixos/modules/virtualisation/incus.nix#L404-L407
        text = ''
          ulimit -l unlimited
          ulimit -n 1048576
          ulimit -u unlimited

          exec ${cfg.package}/bin/incusd --group incus-admin --syslog${lib.optionalString cfg.debug " --debug"}
        '';
      };
    };
  };
}
