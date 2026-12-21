# every module, on every implementation, evaluated
#
# The provider suite proves the contract works. This proves the modules *use* it - which is a
# different question, and the one that goes wrong quietly: a unit requiring a name nothing
# defines, asking for a readiness its backend cannot observe, a boot unit waiting on a shutdown
# one, or forming a cycle. None of that needs a machine to detect. All of it is refused at evaluation,
# by assertions the contract already makes, and until now nothing forced that evaluation for
# anything but the handful of modules the VM tests happen to enable.
#
# 120 modules against 5 implementations is 600 checks. As VM tests that is a day; as
# evaluations it is minutes, because each one only has to build a configuration and read its
# assertions back - no kernel, no image, no boot.
#
# What it does not catch is behaviour: a daemon which starts and does not work, a readiness
# which is declared and not spoken. That is what the provider matrix is for, and why this does
# not replace it.
{
  lib,
  pkgs,
  ...
}:
let
  # its own nixpkgs, which will evaluate unfree packages and ones with no build for this
  # platform. Nothing here is built - the question is whether a module uses the contract
  # correctly - so a licence or a missing aarch64 port is not a failure of the module, and
  # without this nzbget (unrar), 1password, virtualbox and thermald read as broken on any
  # machine that is not an unfree-enabled x86_64 one.
  evalPkgs = import pkgs.path {
    inherit (pkgs.stdenv.hostPlatform) system;
    config = {
      allowUnfree = true;
      allowUnsupportedSystem = true;
    };
  };

  testLib = import ../lib {
    inherit lib;
    pkgs = evalPkgs;
  };

  backends = [
    "finit"
    "dinit"
    "runit"
    "s6-rc"
    "sinit"
    "openrc"
  ];

  # the option which turns each module on, derived from where it lives rather than guessed:
  # modules/services/foo is services.foo, modules/programs/bar is programs.bar
  modulesIn =
    kind:
    lib.filter (n: n != "README.md") (
      lib.attrNames (
        lib.filterAttrs (_: t: t == "directory") (builtins.readDir (../../modules + "/${kind}"))
      )
    );

  # a directory is named after its option nearly always; where it is not, this says so. The
  # mismatch is otherwise silent - the path does not exist, `optional` reads that as "nothing
  # to turn on", and the module is quietly never checked at all.
  optionName = {
    chronyd = "chrony";
  };

  enableOf = name: optionName.${name} or name;

  # a machine with one module turned on and nothing else to distract from it
  nodeFor =
    kind: name: backend:
    {
      modules,
      ...
    }:
    {
      # `imports` cannot come from inside an mkMerge, so it stays at the top level and the
      # computed option path is merged into `config` beneath it
      imports = lib.optional (backend != "finit") modules.${backend};

      config = lib.mkMerge [
        {
          # sinit and nxinit are inits; their `enable` also selects finix-rc
          ${backend}.enable = lib.mkIf (lib.elem backend [
            "sinit"
            "nxinit"
          ]) true;
          providers.services.backend = lib.mkIf (
            !lib.elem backend [
              "sinit"
              "nxinit"
            ]
          ) backend;

          # finix asserts a terminal exists when finit is PID 1, and a device manager is close
          # enough to universal that a machine without one is not the thing being tested here
          services.getty.enable = true;
          #
          # but not when the row is another device manager: two of them on one machine handle every
          # event twice, and both define `devices-settled`, which is a conflict about the test
          # rather than about the module
          services.mdevd.enable =
            !(lib.elem name [
              "udev"
              "gardendevd"
              "keventd"
            ]);
        }

        # `setAttrByPath` rather than a literal: which option turns the module on is computed
        # from where it lives, and Nix takes a dynamic attribute name but not a dynamic path
        (lib.setAttrByPath [ kind (enableOf name) "enable" ] true)
      ];
    };

  # what the module turned out to say, or why asking failed. `tryEval` because a module which
  # throws - a missing required option, an assertion in its own code - should be one failing
  # check rather than something which takes the whole attribute set down with it.
  verdict =
    kind: name: backend:
    let
      # everything is forced *inside* the tryEval. Left lazy, the failure escapes it and lands
      # wherever the value is finally used - which was the derivation's own buildCommand, so a
      # module which could not be evaluated took the check for it down rather than failing it.
      attempt = builtins.tryEval (
        let
          cfg = (testLib.evalNode "machine" (nodeFor kind name backend)).config;

          # a unit set which is never looked at is one whose edges are never checked - and the
          # edges alone are not enough of a look. A module writing an integer into
          # `environment`, which is `attrsOf str`, is a type error the module system raises
          # when that value is demanded and never before: forcing only `requires` meant
          # services.accounts-daemon passed this check for as long as it existed, and failed
          # the first time a machine was actually built from it.
          #
          # Everything cheap is forced. Not `type`, whose command may be a derivation whose
          # own attributes are derivations - that is the deep-forcing the portedness check
          # below has to avoid to stay inside the evaluator.
          units = lib.mapAttrs (_: u: {
            inherit (u)
              requires
              environment
              user
              group
              ;

            # both hold paths, which may be derivations - and a derivation deep-forced is its
            # own attributes deep-forced, which is the stack overflow this check exists to
            # survive rather than cause. The string is what matters here anyway: it is what
            # the fingerprint hashes.
            path = map toString u.path;
            reloadTriggers = map toString (
              u.type.service.reloadTriggers or u.type.oneshot.reloadTriggers or [ ]
            );
          }) cfg.providers.services.units;
          messages = map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions);
        in
        lib.deepSeq units (lib.deepSeq messages messages)
      );
    in
    if attempt.success then attempt.value else [ "evaluation failed" ];

  # what a machine looks like with nothing extra turned on, so that what a module adds can be
  # told from what was already there. Measured on dinit: on finit the backend writes a finit.d
  # file for every unit, so a file a module wrote by hand would not stand out.
  baseline = lib.mapAttrs (_: node: (testLib.evalNode "machine" node).config) {
    dinit = nodeFor "services" "getty" "dinit";
  };

  # `environment.etc."finit.d/<name>.conf".text = lib.mkAfter "# <config path>"` makes finit
  # restart a daemon when its configuration changes. It reaches finit alone: on any other
  # implementation the daemon keeps running with the old configuration. The contract's way is
  # to name the path inside the unit's command, where every implementation's fingerprint sees
  # it.
  restartTriggers =
    cfg: lib.filter (lib.hasPrefix "finit.d/") (lib.attrNames (cfg.environment.etc or { }));

  # A module that still writes finit stanzas no longer evaluates, so the per-backend checks
  # catch it. This catches the restart trigger, which still evaluates.
  portedness =
    kind: name:
    let
      attempt = builtins.tryEval (
        let
          cfg = (testLib.evalNode "machine" (nodeFor kind name "dinit")).config;
          triggers = lib.subtractLists (restartTriggers baseline.dinit) (restartTriggers cfg);
        in
        lib.deepSeq triggers triggers
      );
    in
    if !attempt.success then
      [ ] # whatever is wrong with it, the per-backend checks will say so
    else
      lib.optional (attempt.value != [ ])
        "writes a restart trigger into ${lib.concatStringsSep ", " attempt.value}, so a changed configuration restarts the daemon on finit and is ignored everywhere else - name the config path in the unit's own command instead";

  check =
    kind: name: backend:
    let
      messages = verdict kind name backend ++ lib.optionals (backend == "finit") (portedness kind name);
    in
    pkgs.runCommand "check-${kind}-${name}-${backend}" { } (
      if messages == [ ] then
        "touch $out"
      else
        ''
          echo "${kind}.${name} on ${backend}:" >&2
          ${lib.concatMapStringsSep "\n" (m: "echo ${lib.escapeShellArg m} >&2") messages}
          exit 1
        ''
    );

  # modules which cannot be turned on without being told something first, and so cannot be
  # checked by turning them on. Each is named with what it wants, because the alternative -
  # treating every evaluation failure as "needs configuration" - would have hidden the two real
  # ones this check found on its first run.
  needsConfiguration = {
    sshguard = "settings.FILES, the logs to watch";

    # `user` and `command` have no default, and it asserts that a seat manager exists - all
    # three correctly, which is why turning it on alone cannot work
    autologin = "a user, a command, and a seat manager";

    # `package` has no default: which major version a cluster is created with is not something
    # to pick on somebody's behalf, since moving between them means a dump and a restore
    postgresql = "package, the major version to run";

    # each drives a driver rather than installing one, and each asserts as much
    nvidia-settings = "hardware.nvidia.enable, the driver it configures";
    nvidia-persistenced = "hardware.nvidia.enable, the driver it keeps loaded";
    nvidia-powerd = "hardware.nvidia.enable, the driver it manages power for";
  };

  # a module with no `enable` is one a machine always has - coreutils, modprobe, the shell -
  # and there is nothing to turn on and therefore nothing here to check
  # whether a module has something to turn on.
  #
  # Usually that is `<kind>.<name>.enable`, declared by the module itself. A module which is an
  # alias for another has no options of its own though - mkAliasOptionModule renames the whole
  # subtree, so `services.lix-daemon` is one option standing for `services.nix-daemon` rather
  # than an attribute set with an `enable` inside it. Asking only for the `enable` misses those
  # entirely, which is a module silently never checked - and `services.lix-daemon.enable = true`
  # works perfectly well, forwarding to the module it renames.
  hasEnableAt =
    opts: kind: name:
    let
      path = [
        kind
        (enableOf name)
      ];
      here = lib.attrByPath path null opts;
    in
    if here == null then
      false
    else if here._type or null == "option" then
      true # an alias for a module which has one
    else
      here ? enable;

  optional =
    kind: name:
    hasEnableAt (testLib.evalNode "machine" (nodeFor "services" "getty" "finit")).options kind name;

  # modules whose package cannot be evaluated at all on this platform - not a licence or a
  # missing port, which evalPkgs allows, but a package set which does not exist here, such as
  # the i686 one virtualbox builds against on anything but x86
  platformOnly = lib.optionalAttrs (!pkgs.stdenv.hostPlatform.isx86) {
    virtualbox = "its package needs the i686 package set";
  };

  # modules with an `enable` that do not say which kernels they support. Old names for another
  # module are left out: the module they stand for is marked.
  aliases = [
    "mangowc"
    "openresolv"
  ];

  unmarked =
    let
      node = testLib.evalNode "machine" (nodeFor "services" "getty" "finit");
      marked = node.config.system.supportedKernels;
    in
    lib.concatMap
      (
        kind:
        map (name: "${kind}.${name}") (
          lib.filter (
            name:
            !(lib.elem name aliases)
            && hasEnableAt node.options kind name
            && !(marked ? "${kind}.${enableOf name}")
          ) (modulesIn kind)
        )
      )
      [
        "services"
        "programs"
      ];

  checksFor =
    kind:
    lib.listToAttrs (
      map (name: lib.nameValuePair name (lib.recurseIntoAttrs (lib.genAttrs backends (check kind name))))
        (
          lib.filter (
            name: optional kind name && !(needsConfiguration ? ${name}) && !(platformOnly ? ${name})
          ) (modulesIn kind)
        )
    );
in
{
  services = lib.recurseIntoAttrs (checksFor "services");
  programs = lib.recurseIntoAttrs (checksFor "programs");

  # the modules that list freebsd, evaluated for it
  freebsd = import ./freebsd.nix { inherit lib pkgs; };

  supportedKernels = pkgs.runCommand "check-supported-kernels" { } (
    if unmarked == [ ] then
      "touch $out"
    else
      ''
        echo ${lib.escapeShellArg "these do not use lib.mkIfKernel: ${lib.concatStringsSep ", " unmarked}"} >&2
        exit 1
      ''
  );
}
