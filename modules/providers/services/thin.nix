# The harmonix-rc service manager (pkgs/harmonix-rc), which runs under a minimal PID 1 such as sinit or
# nxinit (see providers.init).
#
# Builds the JSON manifest harmonix-rc reads, how PID 1 runs it, switch commands and feature set.
{
  pkgs,
  lib,
}:
let
  readinessLib = import ./readiness.nix { inherit pkgs lib; };
  shutdownLib = import ./shutdown.nix { inherit pkgs lib; };

  harmonixRc = lib.getExe (pkgs.callPackage ../../../pkgs/harmonix-rc { });

  kindOf = unit: lib.head (lib.attrNames unit.type);
  variantOf = unit: unit.type.${kindOf unit};
in
rec {
  # Runtime state. Its layout is read by switch and `ctl status`; see pkgs/harmonix-rc/src/latch.rs.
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
    pkgs.writeText "harmonix-rc-manifest.json" (
      builtins.toJSON {
        latch_dir = latchDir;
        inherit shell chpst;
        shutdown_command = shutdownCommand;
        units = lib.mapAttrs unitJson enabled;
      }
    );

  # How PID 1 runs the initrd's harmonix-rc
  initrdHostedFor =
    cfg:
    let
      manifest = initrdManifestFor cfg;
    in
    {
      child = "${harmonixRc} init ${manifest}";
      stop = "${harmonixRc} stop ${manifest}";
    };

  # How PID 1 runs harmonix-rc: `child` never returns; `stop` stops every unit and returns.
  hostedFor =
    cfg:
    let
      manifest = manifestFor cfg;
    in
    {
      child = "${harmonixRc} init ${manifest}";
      stop = "${harmonixRc} stop ${manifest}";
    };

  switchFor =
    cfg:
    let
      manifest = manifestFor cfg;
    in
    {
      list = pkgs.writeShellScript "harmonix-rc-list" ''
        exec ${harmonixRc} list ${manifest}
      '';

      activate = pkgs.writeShellScript "harmonix-rc-activate" ''
        exec ${harmonixRc} activate ${manifest}
      '';

      deactivate = pkgs.writeShellScript "harmonix-rc-deactivate" ''
        exec ${harmonixRc} deactivate ${manifest}
      '';
    };

  statusFor = cfg: "${harmonixRc} status ${manifestFor cfg}";

  # ---- a user's tree ----
  #
  # Each user's harmonix-rc runs in their session, as them, with its state in userRoot.

  userRoot = user: "/run/user-services/${user}";

  # `u`: providers.services.users.<user>. Users have no shutdown units, and their units are not
  # switched, so the fingerprint is only the name.
  userManifestFor =
    user: u:
    manifestWith {
      latchDir = "${userRoot user}/latch";
      inherit (u) units;
      fingerprintOf = name: name;
      logCommands = u.log.commands;
      shell = lib.getExe pkgs.bash;
      chpst = lib.getExe' pkgs.runit "chpst";
      pathOf = unit: lib.filter (s: s != "") (lib.splitString ":" (lib.makeBinPath unit.path));
      shutdownCommand = null;
      commandOf =
        _: _: command:
        command;
    };

  # providers.services.user.implementations entry, given providers.services.users
  userImplementationFor =
    users:
    let
      manifest = user: userManifestFor user users.${user};
      latch = user: "${userRoot user}/latch";
    in
    {
      # A lock, so a second session for the user starts nothing. The last session's latches are
      # cleared: a stale `.stop` would keep a unit from restarting, a stale `.ready` would release
      # its dependants early.
      supervisor.command = user: [
        (toString (
          pkgs.writeShellScript "harmonix-rc-user-${user}" ''
            set -e
            ${lib.getExe' pkgs.coreutils "mkdir"} -p ${latch user}
            exec 9>${userRoot user}/lock
            if ! ${lib.getExe' pkgs.util-linux "flock"} -n 9; then
              echo "harmonix-rc: a tree for ${user} is already running" >&2
              exit 1
            fi
            ${lib.getExe' pkgs.coreutils "rm"} -f ${latch user}/*.ready ${latch user}/*.stop ${latch user}/*.pid
            exec ${harmonixRc} init ${manifest user}
          ''
        ))
      ];

      # stops the units in order; the launcher then kills `init`
      supervisor.stop = user: [
        harmonixRc
        "stop"
        "${manifest user}"
      ];

      status = user: "${harmonixRc} status ${manifest user}";

      # `<verb> <unit>`, translated to harmonix-rc's activate and deactivate
      ctl =
        user:
        toString (
          pkgs.writeShellScript "harmonix-rc-user-ctl-${user}" ''
            verb="$1"
            shift
            rc() { printf '%s\n' "$@" | ${harmonixRc} "$verb" ${manifest user}; }
            case "$verb" in
              start) verb=activate; rc "$@" ;;
              stop) verb=deactivate; rc "$@" ;;
              restart)
                verb=deactivate; rc "$@"
                verb=activate; rc "$@"
                ;;
              status) exec ${harmonixRc} status ${manifest user} ;;
              *)
                echo "harmonix-rc: unknown verb $verb" >&2
                exit 2
                ;;
            esac
          ''
        );
    };

  # what harmonix-rc supports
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
