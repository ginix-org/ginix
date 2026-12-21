# nixpkgs' lib with what every module here expects of it. Whatever evaluates the modules passes
# its lib through this.
lib:
lib.extend (
  final: _: {
    # mkIfKernel config "services.foo" [ "linux" ] { ... }
    #
    # `mkIf config.services.foo.enable`, for a module that supports only the listed kernels. On
    # any other its config is dropped, and enabling it fails an assertion in ./kernels.nix.
    #
    # `config` is an argument, since the result is part of the module's own `config`.
    mkIfKernel =
      config: name: kernels: content:
      final.mkMerge [
        { system.supportedKernels.${name} = kernels; }
        (final.mkIf (
          final.getAttrFromPath (final.splitString "." name ++ [ "enable" ]) config
          && final.elem config.system.kernel kernels
        ) content)
      ];
  }
)
