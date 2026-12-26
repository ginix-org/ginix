{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib)
    mkIf
    mkOption
    types
    ;

  gidOf = name: toString config.ids.gids.${name};

  cfg = config.services.mdevd;

  # Rules for the special standalone devices to be created at boot.
  specialRules =
    let
      tty = gidOf "tty";
    in
    ''
      null      0:0 666
      zero      0:0 666
      full      0:0 666
      random    0:0 444
      urandom   0:0 444
      hwrandom  0:0 444

      ptmx        0:${tty} 666
      pty.*       0:${tty} 660
      tty         0:${tty} 666
      tty[0-9]+   0:${tty} 660

      vcsa[0-9]*  0:${tty} 660
      ttyS[0-9]*  0:${gidOf "uucp"} 660

      snd/.*      0:${gidOf "audio"} 660

      dri/.*      0:${gidOf "video"} 660
      video[0-9]+ 0:${gidOf "video"} 660
    '';

  # Insert modules for devices with a modalias.
  # Use @ prefix to run via /bin/sh on add events.
  modaliasRule = ''-$MODALIAS=.* 0:0 660 @${lib.getExe' pkgs.kmod "modprobe"} -q "$MODALIAS"'';

  # We need symlinks in /dev/disk/{by-id,by-label,by-uuid,by-partlabel,by-partuuid}
  # so we run this script for block device events.
  # Requires blkid from util-linux be on $PATH.
  #
  # Note: The by-id symlinks just use the device name as a placeholder.
  # Real unique IDs would require querying device serial numbers, etc.
  # mdevd runs this with its own environment, so the script sets its own PATH
  devDiskScript = pkgs.writeScript "mdevd-disk.sh" ''
    #!/bin/sh
    PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.util-linux
      ]
    }:$PATH
    export PATH

    case "$ACTION" in
      add)
        # Create by-id symlink (using device name as placeholder ID)
        mkdir -p /dev/disk/by-id
        ln -sf "../../$MDEV" "/dev/disk/by-id/$MDEV"

        # Create by-label, by-uuid, by-partlabel and by-partuuid symlinks from blkid output
        blkid --output export "/dev/$MDEV" 2>/dev/null | while IFS='=' read -r key value; do
          case "$key" in
            LABEL)
              mkdir -p /dev/disk/by-label
              ln -sf "../../$MDEV" "/dev/disk/by-label/$value"
              ;;
            UUID)
              mkdir -p /dev/disk/by-uuid
              ln -sf "../../$MDEV" "/dev/disk/by-uuid/$value"
              ;;
            PARTLABEL)
              mkdir -p /dev/disk/by-partlabel
              ln -sf "../../$MDEV" "/dev/disk/by-partlabel/$value"
              ;;
            PARTUUID)
              mkdir -p /dev/disk/by-partuuid
              ln -sf "../../$MDEV" "/dev/disk/by-partuuid/$value"
              ;;
          esac
        done
        ;;
      remove)
        # Remove symlinks pointing to this device.
        # We scan directories instead of calling blkid since the device may already be gone.
        #
        # Guard against a fast remove+add reorder
        for dir in /dev/disk/by-id /dev/disk/by-label /dev/disk/by-uuid /dev/disk/by-partlabel /dev/disk/by-partuuid; do
          [ -d "$dir" ] || continue
          for link in "$dir"/*; do
            [ -L "$link" ] || continue
            target=$(readlink "$link")
            case "$target" in
             "../../$MDEV")
                [ -e "/dev/$MDEV" ] && continue
                rm -f "$link"
                ;;
            esac
          done
        done
        ;;
    esac
  '';

  # Use * prefix to run via /bin/sh on any action (add/remove).
  devDiskRule = "-SUBSYSTEM=block;.* 0:${gidOf "disk"} 660 *${devDiskScript}";

  # a store path, not read back from `environment.etc`: on backends that keep fingerprints in
  # /etc that would be a cycle
  mdevConf = pkgs.writeText "mdev.conf" config.services.mdevd.hotplugRules;

  # mdevd matches the full device path, e.g. `snd/pcmC0D0p`.
  # Allow any directory before the kernel name.
  globToRegex =
    lib.replaceStrings
      [
        "."
        "+"
        "("
        ")"
        "{"
        "}"
        "|"
        "$"
        "*"
        "?"
        "[!"
      ]
      [
        "\\."
        "\\+"
        "\\("
        "\\)"
        "\\{"
        "\\}"
        "\\|"
        "\\$"
        "[^/]*"
        "[^/]"
        "[^"
      ];

  # Anchored: `usb` must not match `usbmisc`.
  mdevMatch =
    m:
    lib.optionalString (m.subsystem != null) "SUBSYSTEM=^${m.subsystem}$;"
    + lib.optionalString (m.devtype != null) "DEVTYPE=^${m.devtype}$;"
    + (if m.kernel != null then "(.*/)?${globToRegex m.kernel}" else ".*");

  # @ add, $ remove, * any. All run via /bin/sh.
  mdevOn = {
    add = "@";
    remove = "$";
    any = "*";
  };

  devices = config.providers.devices;

  # A line without a leading `-` ends matching.
  # Attributes and actions continue (order 400) and create no node (`!`).
  # Nodes stop (order 900), ahead of the built-in rules.
  # `extra` comes after the built-in rules.
  carryOn =
    lib.concatLists (
      lib.mapAttrsToList (_: a: [
        "-${mdevMatch a.match} root:root 0600 ! @${lib.getExe' pkgs.coreutils "chgrp"} ${a.group} /sys$DEVPATH/${a.attribute}"
        "-${mdevMatch a.match} root:root 0600 ! @${lib.getExe' pkgs.coreutils "chmod"} ${a.mode} /sys$DEVPATH/${a.attribute}"
      ]) devices.rules.attributes
    )
    ++ lib.mapAttrsToList (
      _: a: "-${mdevMatch a.match} root:root 0600 ! ${mdevOn.${a.on}}${a.command}"
    ) devices.rules.actions;

  stopping = lib.mapAttrsToList (
    _: n: "${mdevMatch n.match} ${n.owner}:${n.group} ${n.mode}"
  ) devices.rules.nodes;

  extra = devices.rules.extra.mdevd or "";

  contractRules = lib.mkMerge [
    (lib.mkIf (carryOn != [ ]) (lib.mkOrder 400 (lib.concatLines carryOn)))
    (lib.mkIf (stopping != [ ]) (lib.mkOrder 900 (lib.concatLines stopping)))
    (lib.mkIf (extra != "") extra)
  ];
in
{
  imports = [
    ./providers.devices.nix
    ./providers.services.nix
  ];

  options.services.mdevd = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [mdevd](${pkgs.mdevd.meta.homepage}) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.mdevd;
      defaultText = lib.literalExpression "pkgs.mdevd";
      description = ''
        The package to use for `mdevd`.
      '';
    };

    debug = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable debug logging.
      '';
    };

    nlgroups = lib.mkOption {
      type = with lib.types; nullOr ints.unsigned;
      default = null;
      description = ''
        After `mdevd` has handled the uevents for hotplugged devices, rebroadcast them to the netlink groups identified
        by the mask {option}`nlgroups`.

        ::: {.note}
        A value of `4` will make the daemon rebroadcast kernel uevents to `libudev-zero`.
        :::
      '';
    };

    hotplugRules = mkOption {
      type = types.lines;
      description = ''
        Mdevd rules for hotplug events.
        These rules are active after the initial `mdevd` daemon
        has coldbooted with the `services.mdevd.coldplug` rules.
      '';
    };

    coldplugRules = mkOption {
      type = types.lines;
      description = ''
        Mdeved rules for coldplug events during the initramfs stage of booting.
      '';
    };

    # for providers.services.nix: a unit names the files it reads, so a change restarts it
    mdevConf = lib.mkOption {
      type = lib.types.raw;
      internal = true;
      readOnly = true;
      default = mdevConf;
      description = "Generated by this module, named by its units.";
    };
  };

  config = mkIf cfg.enable {
    # an unknown user or group in mdev.conf stops mdevd handling any device
    assertions = lib.concatLists (
      lib.mapAttrsToList (name: n: [
        {
          assertion = config.users.users ? ${n.owner};
          message = "providers.devices.rules.nodes.${name}: owner `${n.owner}` is not in users.users.";
        }
        {
          assertion = config.users.groups ? ${n.group};
          message = "providers.devices.rules.nodes.${name}: group `${n.group}` is not in users.groups.";
        }
      ]) devices.rules.nodes
    );

    # Populate with boot rules.
    services.mdevd = {
      hotplugRules = lib.mkMerge [
        # fallthrough rules at the top
        (lib.mkOrder 250 modaliasRule)
        (lib.mkBefore devDiskRule)
        specialRules
        contractRules
      ];
      coldplugRules = lib.mkMerge [
        # initrd console node
        (lib.mkIf config.hardware.console.enable "-console 0:${gidOf "tty"} 600")

        (lib.concatLines [
          modaliasRule
          specialRules
          devDiskRule
        ])
      ];

      # rebroadcast for libudev-zero
      nlgroups = lib.mkIf devices.forwardEvents (lib.mkDefault 4);
    };

    environment.etc."mdev.conf".source = mdevConf;

    system.switch.inhibitors.device-manager = "mdevd";

    # build out the default initramfs image
    boot.initrd = {
      path = [
        config.services.mdevd.package
        pkgs.execline
        pkgs.util-linux
      ];

      contents = [
        {
          target = "/etc/mdev.conf";
          source = pkgs.writeText "mdev.conf" config.services.mdevd.coldplugRules;
        }
        {
          source = devDiskScript;
          target = "/etc/mdevd-disk.sh";
        }
      ];
    };

    providers.services.initrd.units = {
      mdevd = {
        description = "device event daemon (mdevd)";
        requires = [ "kernel-modules" ];
        # the initramfs has mdevd, rm and sleep on its PATH
        type.service = import ./readiness.nix { inherit pkgs lib; } {
          supported = config.providers.services.initrd.supportedFeatures.readiness;
          file = "/run/initrd-mdevd.ready";
          bin = "";
          command = "mdevd -O 2";
        };
      };

      mdevd-coldplug = {
        description = "coldplug devices (mdevd)";
        requires = [ "mdevd" ];
        type.oneshot.command = "mdevd-coldplug -O 2";
      };
    };
  };
}
