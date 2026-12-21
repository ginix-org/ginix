# The kernel being built for, and the kernels each module supports.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  inherit (config.system) kernel;

  enabled = name: lib.attrByPath (lib.splitString "." name ++ [ "enable" ]) false config;

  # a module's files each name its kernels, and must agree
  kernels =
    lib.types.listOf (
      lib.types.enum [
        "linux"
        "freebsd"
      ]
    )
    // {
      merge = lib.mergeEqualOption;
    };
in
{
  options.system.kernel = lib.mkOption {
    type = lib.types.str;
    readOnly = true;
    internal = true;
    default = pkgs.stdenv.hostPlatform.parsed.kernel.name;
    description = ''
      The kernel this system is built for.
    '';
  };

  options.system.supportedKernels = lib.mkOption {
    type = lib.types.attrsOf kernels;
    default = { };
    internal = true;
    description = ''
      The kernels each imported module supports, by the path of its options. Set through
      `lib.mkIfKernel`.
    '';
  };

  config.assertions = lib.mapAttrsToList (name: supported: {
    assertion = enabled name -> lib.elem kernel supported;
    message = "${name} only supports ${lib.concatStringsSep ", " supported}, but this system is built for ${kernel}.";
  }) config.system.supportedKernels;
}
