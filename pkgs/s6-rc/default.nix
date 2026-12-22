# Vendored s6-rc: nixpkgs s6-rc plus the local fixes (patch headers give the why).
# Rebase the patches on s6-rc version bumps; tests/providers/core/s6rc-update.nix
# drives the patched s6-rc-update directly.
{
  s6-rc,
}:
s6-rc.overrideAttrs (old: {
  patches = (old.patches or [ ]) ++ [
    ./0001-no-restart-on-new-dependency.patch
    ./0002-pipe-topology-change.patch
  ];
})
