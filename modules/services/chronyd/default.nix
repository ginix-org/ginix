{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.chrony;

  notifySupport = lib.versionAtLeast cfg.package.version "4.9";
in
{
  imports = [ ./providers.services.nix ];

  options.services.chrony = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [chrony](${pkgs.chrony.meta.homepage}) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.chrony;
      defaultText = lib.literalExpression "pkgs.chrony";
      apply =
        package:
        if cfg.debug then
          package.overrideAttrs (o: {
            configureFlags = o.configureFlags ++ [ "--enable-debug" ];
          })
        else
          package;
      description = ''
        The package to use for `chrony`.
      '';
    };

    debug = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable debug logging.
      '';
    };

    extraArgs = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      description = ''
        Additional arguments to pass to `chrony`. See {manpage}`chronyd(8)`
        for additional details.
      '';
    };

    configFile = lib.mkOption {
      type = lib.types.path;
      default = pkgs.writeText "chrony.conf" ''
        server 0.nixos.pool.ntp.org iburst
        server 1.nixos.pool.ntp.org iburst
        server 2.nixos.pool.ntp.org iburst
        server 3.nixos.pool.ntp.org iburst
        makestep 1.0 3
        rtcsync
        allow
        clientloglimit 100000000
        leapsectz right/UTC
        driftfile /var/lib/chrony/drift
        dumpdir /var/run/chrony
      '';
    };
  };

  config = lib.mkIfKernel config "services.chrony" [ "linux" "freebsd" ] {
    services.chrony.extraArgs = [
      "-n"
      "-u"
      "chrony"
      "-f"
      (toString cfg.configFile)
    ]
    ++ lib.optionals cfg.debug [
      "-L"
      "-1"
    ];

    environment.systemPackages = [ cfg.package ];

    users.users = {
      chrony = {
        uid = config.ids.uids.chrony;
        group = "chrony";
        description = "chrony daemon user";
        home = "/var/lib/chrony";
      };
    };

    users.groups = {
      chrony.gid = config.ids.gids.chrony;
    };

  };
}
