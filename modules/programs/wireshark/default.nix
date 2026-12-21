{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.wireshark;
in
{
  options.programs.wireshark = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [wireshark](${pkgs.wireshark.meta.homepage}) and create a
        `wireshark` group. What members of that group may capture is decided by
        {option}`programs.wireshark.dumpcap.enable` and
        {option}`programs.wireshark.usbmon.enable`; by default they may capture
        network traffic but not USB traffic.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.wireshark-cli;
      defaultText = lib.literalExpression "pkgs.wireshark-cli";
      description = ''
        The package to use for `wireshark`. `pkgs.wireshark` for the Qt
        interface.
      '';
    };

    dumpcap.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Whether members of the `wireshark` group may capture network traffic.
        Wraps `dumpcap` with the capabilities it needs, owned by that group.
      '';
    };

    usbmon.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether members of the `wireshark` group may capture USB traffic. Adds
        udev rules giving that group read access to the `usbmon` subsystem.
      '';
    };
  };

  config = lib.mkIfKernel config "programs.wireshark" [ "linux" ] {
    environment.systemPackages = [ cfg.package ];

    users.groups.wireshark = { };

    # dumpcap opens interfaces, so it gets cap_net_raw and cap_net_admin rather than setuid root
    security.wrappers.dumpcap = lib.mkIf cfg.dumpcap.enable {
      source = "${cfg.package}/bin/dumpcap";
      capabilities = "cap_net_raw,cap_net_admin+eip";
      owner = "root";
      group = "wireshark";
      permissions = "u+rx,g+x";
    };

    providers.devices.rules.nodes.usbmon = lib.mkIf cfg.usbmon.enable {
      match.subsystem = "usbmon";
      group = "wireshark";
      mode = "0640";
    };
  };
}
