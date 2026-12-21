# The finix-rc service manager (pkgs/finix-rc), which runs under a minimal PID 1 such as sinit or
# nxinit (see providers.init).
#
# Builds the JSON manifest finix-rc reads, how PID 1 runs it, switch commands and feature set.
{
  pkgs,
  lib,
}:
let
  readinessLib = import ./readiness.nix { inherit pkgs lib; };
  shutdownLib = import ./shutdown.nix { inherit pkgs lib; };

  finixRc = lib.getExe (pkgs.callPackage ../../../pkgs/finix-rc { });

  kindOf = unit: lib.head (lib.attrNames unit.type);
  variantOf = unit: unit.type.${kindOf unit};
in
rec {
  # Runtime state. Its layout is read by switch and `ctl status`; see pkgs/finix-rc/src/latch.rs.
  latchDir = "/run/providers-services";

  # The initrd's, apart from the system's: /run moves to the system with switch_root.
  initrdLatchDir = "/run/initrd-services";

  # The system's manifest. The graph is resolved here, so nothing is ordered at boot.
  manifestFor =
    cfg:
    manifestWith {
      inherit latchDir;
      inherit (cfg) units;
      fingerprintOf = name: cfg.switch.fingerprints.${name};
      logCommands = cfg.log.commands;

      # runs unit commands, which are command lines
      shell = lib.getExe pkgs.bash;

      # drops privileges for `user`/`group`, including supplementary groups
      chpst = lib.getExe' pkgs.runit "chpst";

      pathOf = unit: lib.filter (s: s != "") (lib.splitString ":" (lib.makeBinPath unit.path));
      shutdownCommand = shutdownLib.scriptFor cfg;
      commandOf =
        _: _: command:
        command;
    };

  # The initrd's manifest: busybox's shell, packages on the initramfs PATH, and a oneshot that
  # fails runs `failureCommand`.
  initrdManifestFor =
    cfg:
    manifestWith {
      latchDir = initrdLatchDir;
      inherit (cfg) units;
      fingerprintOf = name: name;
      logCommands = cfg.log.commands;
      shell = "/bin/sh";
      chpst = "/bin/chpst";

      # boot.initrd.path has them
      pathOf = _: [ ];
      shutdownCommand = null;

      commandOf =
        name: kind: command:
        if kind == "oneshot" then
          "(\n${command}\n) || ${cfg.failureCommand} ${lib.escapeShellArg "${name} failed"}"
        else
          command;
    };

  manifestWith =
    {
      latchDir,
      units,
      fingerprintOf,
      logCommands,
      shell,
      chpst,
      pathOf,
      shutdownCommand,
      commandOf,
    }:
    let
      # shutdown units run from `shutdown_command` instead
      enabled = shutdownLib.bootSideOf units;

      unitJson =
        name: unit:
        let
          kind = kindOf unit;
          v = variantOf unit;
        in
        {
          fingerprint = fingerprintOf name;
          inherit (unit) requires;
          inherit kind;
          command = commandOf name kind v.command;
          inherit (unit) user group;

          # makeBinPath split into a list, so it matches the other backends
          path = pathOf unit;

          inherit (unit) environment;

          # null means `fork` or `s6`. `notify` is refused for these backends.
          readiness_command = if kind == "service" then readinessLib.scriptFor name v.readiness else null;

          # the flag naming the descriptor, "" for none
          readiness_s6 =
            if kind == "service" && v.readiness ? s6 then
              (if v.readiness.s6.flag == null then "" else v.readiness.s6.flag)
            else
              null;

          log_command = logCommands.${name};
        };
    in
    pkgs.writeText "finix-rc-manifest.json" (
      builtins.toJSON {
        latch_dir = latchDir;
        inherit shell chpst;
        shutdown_command = shutdownCommand;
        units = lib.mapAttrs unitJson enabled;
      }
    );

  # How PID 1 runs the initrd's finix-rc
  initrdHostedFor =
    cfg:
    let
      manifest = initrdManifestFor cfg;
    in
    {
      child = "${finixRc} init ${manifest}";
      stop = "${finixRc} stop ${manifest}";
    };

  # How PID 1 runs finix-rc: `child` never returns; `stop` stops every unit and returns.
  hostedFor =
    cfg:
    let
      manifest = manifestFor cfg;
    in
    {
      child = "${finixRc} init ${manifest}";
      stop = "${finixRc} stop ${manifest}";
    };

  switchFor =
    cfg:
    let
      manifest = manifestFor cfg;
    in
    {
      list = pkgs.writeShellScript "finix-rc-list" ''
        exec ${finixRc} list ${manifest}
      '';

      activate = pkgs.writeShellScript "finix-rc-activate" ''
        exec ${finixRc} activate ${manifest}
      '';

      deactivate = pkgs.writeShellScript "finix-rc-deactivate" ''
        exec ${finixRc} deactivate ${manifest}
      '';
    };

  statusFor = cfg: "${finixRc} status ${manifestFor cfg}";

  # what finix-rc supports
  supportedFeatures = {
    # stopping is TERM then KILL on a fixed schedule
    startTimeout = false;
    stopTimeout = false;
    timeoutKill = false;
    finish = false;
    oneshotDown = false;

    # no pidfile: the respawn loop would restart a forking daemon forever
    readiness = [
      "fork"
      "s6"
      "waitFor.socket"
      "waitFor.path"
      "waitFor.check"
    ];

    user = true;
    group = true;
    path = true;
  };
}
