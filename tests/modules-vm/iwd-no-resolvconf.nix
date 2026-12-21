# iwd without resolvconf: told NameResolvingService = "none", it still
# associates and configures the link itself, from its projected /etc.
{
  pkgs,
  lib,
  backend,
  ...
}:
import ./iwd.nix {
  inherit pkgs lib backend;
  resolvconf = false;
}
