# Commands that differ between kernels.
#
# The module that owns a job says how each kernel does it, and units run the one for the kernel
# being built for:
#
#     system.commands.setHostname = {
#       linux = "...";
#       freebsd = "...";
#     };
#
#     type.oneshot.command = config.system.run.setHostname;
#
# An entry may be a function. Only for jobs every kernel does; a feature only one kernel has is
# disabled on the others instead.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  kernel = pkgs.stdenv.hostPlatform.parsed.kernel.name;
in
{
  options.system.commands = lib.mkOption {
    # lazy, so other kernels' packages are never evaluated
    type = with lib.types; attrsOf (lazyAttrsOf raw);
    default = { };
    internal = true;
    description = ''
      Commands by job, then by kernel, as named by `stdenv.hostPlatform.parsed.kernel.name`.
    '';
  };

  options.system.run = lib.mkOption {
    type = with lib.types; lazyAttrsOf raw;
    readOnly = true;
    internal = true;
    description = ''
      {option}`system.commands` for the kernel this system is built for.
    '';
  };

  config.system.run = lib.mapAttrs (
    job: kernels: kernels.${kernel} or (throw "system.commands.${job} has no command for ${kernel}")
  ) config.system.commands;
}
