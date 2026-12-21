{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.virtualbox;

  # USB passthrough nodes under /dev/vboxusb
  usbNode = pkgs.writeShellScript "vbox-usb-node" ''
    create=${cfg.package}/libexec/virtualbox/VBoxCreateUSBNode.sh

    case "$ACTION" in
      add) exec "$create" "$MAJOR" "$MINOR" "$(${pkgs.coreutils}/bin/cat "/sys$DEVPATH/bDeviceClass")" ;;
      remove) exec "$create" --remove "$MAJOR" "$MINOR" ;;
    esac
  '';
in
{
  options.programs.virtualbox = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [virtualbox](${pkgs.virtualbox.meta.homepage}).

        ::: {.note}
        In order to pass USB devices from the host to guests, a user
        needs to be added to the `vboxusers` group.
        :::
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.virtualbox;
      defaultText = lib.literalExpression "pkgs.virtualbox";
      description = ''
        The package to use for `virtualbox`.
      '';
    };
  };

  config = lib.mkIfKernel config "programs.virtualbox" [ "linux" ] {
    boot.kernelModules = [
      "vboxdrv"
      "vboxnetadp"
      "vboxnetflt"
    ];

    boot.extraModulePackages = [
      (config.boot.kernelPackages.virtualbox.override { virtualbox = cfg.package; })
    ];

    environment.systemPackages = [ cfg.package ];

    providers.devices.rules.actions.vbox-usb = {
      match = {
        subsystem = "usb";
        devtype = "usb_device";
      };
      on = "any";
      command = "${usbNode}";
    };

    providers.devices.rules.nodes = {
      vboxdrv = {
        match.kernel = "vboxdrv";
        group = "vboxusers";
        mode = "0660";
      };
      vboxdrvu = {
        match.kernel = "vboxdrvu";
        mode = "0666";
      };
      vboxnetctl = {
        match.kernel = "vboxnetctl";
        group = "vboxusers";
        mode = "0660";
      };
    };

    users.groups = {
      vboxusers.gid = config.ids.gids.vboxusers;
    };
  };
}
