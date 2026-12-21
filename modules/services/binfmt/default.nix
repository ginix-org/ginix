# binfmt_misc: run foreign binaries through an interpreter, registered by a oneshot at boot.
#
# Interpreters are registered as `/run/binfmt/<name>` symlinks: the kernel's path field is 127
# bytes, and `fixBinary` opens the interpreter at registration.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.boot.binfmt;

  registrationLine =
    name:
    {
      recognitionType,
      offset,
      magicOrExtension,
      mask,
      preserveArgvZero,
      openBinary,
      matchCredentials,
      fixBinary,
      ...
    }:
    let
      type = if recognitionType == "magic" then "M" else "E";
      flags =
        if !(matchCredentials -> openBinary) then
          throw "boot.binfmt.registrations.${name}: openBinary = false is not possible with matchCredentials = true."
        else
          lib.optionalString preserveArgvZero "P"
          + lib.optionalString (openBinary && !matchCredentials) "O"
          + lib.optionalString matchCredentials "C"
          + lib.optionalString fixBinary "F";
    in
    ":${name}:${type}:${toString offset}:${magicOrExtension}:${toString mask}:/run/binfmt/${name}:${flags}";

  interpreterPath =
    name:
    { interpreter, wrapInterpreterInShell, ... }:
    if wrapInterpreterInShell then
      pkgs.writeShellScript "${name}-interpreter" ''
        exec -- ${interpreter} "$@"
      ''
    else
      interpreter;

  register = pkgs.writeShellScript "binfmt-register" ''
    set -eu

    # registrations last until unmount; clear them so re-registering succeeds
    if [ -w /proc/sys/fs/binfmt_misc/status ]; then
      echo -1 > /proc/sys/fs/binfmt_misc/status
    fi

    ${pkgs.coreutils}/bin/mkdir -p /run/binfmt

    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (name: reg: ''
        ${pkgs.coreutils}/bin/ln -sfn ${lib.escapeShellArg (toString (interpreterPath name reg))} /run/binfmt/${name}
        printf '%s' ${lib.escapeShellArg (registrationLine name reg)} > /proc/sys/fs/binfmt_misc/register
      '') cfg.registrations
    )}
  '';
in
{
  options.boot.binfmt = {
    registrations = lib.mkOption {
      default = { };
      description = ''
        Binary formats to register with the kernel, each mapping a way of recognising a binary
        to the interpreter that runs it.

        There is no `boot.binfmt.emulatedSystems`; register qemu interpreters here directly.
      '';
      example = lib.literalExpression ''
        {
          fex-x86_64 = {
            interpreter = lib.getExe' pkgs.fex-headless "FEXInterpreter";
            magicOrExtension = "\\x7fELF\\x02\\x01\\x01\\x00";
            mask = "\\xff\\xff\\xff\\xff\\xff\\xfe\\xfe\\x00";
          };
        }
      '';

      type = lib.types.attrsOf (
        lib.types.submodule (
          { config, name, ... }:
          {
            options = {
              recognitionType = lib.mkOption {
                type = lib.types.enum [
                  "magic"
                  "extension"
                ];
                default = "magic";
                description = "Whether to recognise the binary by a magic sequence or by a filename extension.";
              };

              offset = lib.mkOption {
                type = lib.types.int;
                default = 0;
                description = "The byte offset of the magic sequence. Meaningless for an extension.";
              };

              magicOrExtension = lib.mkOption {
                type = lib.types.str;
                description = ''
                  The magic sequence to match, or the filename extension (without its dot).

                  Written to the kernel as given, so the escapes the kernel understands -
                  `\x` for a byte, `\\` for a backslash - are the escapes to use.
                '';
              };

              mask = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                description = ''
                  A mask applied to the candidate bytes before comparing them with
                  {option}`magicOrExtension`, so that a field which varies can be ignored.
                  `null` means every byte must match.
                '';
              };

              preserveArgvZero = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = "Pass the original argv[0] to the interpreter (the `P` flag).";
              };

              openBinary = lib.mkOption {
                type = lib.types.bool;
                default = config.matchCredentials;
                defaultText = lib.literalExpression "config.matchCredentials";
                description = ''
                  Open the binary and pass the descriptor to the interpreter rather than its
                  path (the `O` flag). Implied by {option}`matchCredentials`.
                '';
              };

              matchCredentials = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = ''
                  Launch the interpreter with the credentials the binary would have had,
                  setuid bits included (the `C` flag). Implies {option}`openBinary`.
                '';
              };

              fixBinary = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = ''
                  Open the interpreter at registration time and hold it open, so that the
                  format keeps working inside a mount namespace which cannot see the
                  interpreter's path (the `F` flag).
                '';
              };

              interpreter = lib.mkOption {
                type = lib.types.path;
                description = ''
                  The interpreter to hand a matching binary to.

                  Reached through `/run/binfmt/${name}` rather than directly: the kernel's
                  field for this is 127 bytes, which a store path does not reliably fit in.
                '';
              };

              wrapInterpreterInShell = lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = ''
                  Whether to wrap {option}`interpreter` in a shell script. Needed when it is
                  itself a script, since the kernel will not run one binfmt interpreter
                  through another. Turn it off for a real ELF binary, and for
                  {option}`fixBinary`, which needs something openable.
                '';
              };
            };
          }
        )
      );
    };
  };

  config = lib.mkMerge [
    { system.supportedKernels."services.binfmt" = [ "linux" ]; }

    (lib.mkIf (cfg.registrations != { }) {
      boot.supportedFilesystems.binfmt_misc.enable = true;

      fileSystems."/proc/sys/fs/binfmt_misc" = {
        device = "binfmt_misc";
        fsType = "binfmt_misc";
        options = [
          "nosuid"
          "nodev"
          "noexec"
          "nofail"
        ];
      };

      providers.services.units.binfmt = {
        description = "register binary formats with the kernel";

        # early, before anything may exec a foreign binary. The binfmt_misc mount is an fstab
        # entry, so `mount-filesystems` provides it.
        requires = config.providers.services.lib.present [ "mount-filesystems" ];

        type.oneshot.command = toString register;
      };
    })
  ];
}
