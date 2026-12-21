{ lib, ... }:
{
  imports = [ ./kernels.nix ];

  _module.args.utils = import ./utils.nix { inherit lib; };
}
