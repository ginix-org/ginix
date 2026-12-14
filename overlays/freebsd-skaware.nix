# skaware packages cross-built for FreeBSD
#
# Two nixpkgs packaging bugs surface only there, both verified by
# cross-building s6-rc for x86_64-unknown-freebsd from Linux:
#
# - build-skaware-package puts the *target* pkg-config in
#   nativeBuildInputs. A FreeBSD binary cannot run on the Linux
#   builder, so execline's configure dies with "pkg-config: command
#   not found" while probing libskarnet. The build-platform
#   pkg-config has to come first.
# - skalibs' sysdeps enable pthread_mutex_timedlock, which on
#   FreeBSD lives in libthr, not libc. s6's link then fails with an
#   undefined symbol unless -pthread reaches it.
#
# Both belong in nixpkgs proper - the pkg-config half in
# build-skaware-package.nix, the -pthread half in skalibs' own
# link - and this overlay carries them, scoped to the execline/s6/s6-rc
# stack only (libskarnet itself is unchanged; the three consumers link
# -pthread around its sysdep), until they land there.
final: prev:
let
  inherit (prev) lib;
in
lib.optionalAttrs prev.stdenv.hostPlatform.isFreeBSD {
  execline = prev.execline.overrideAttrs (old: {
    nativeBuildInputs = [ final.pkgsBuildBuild.pkg-config ] ++ (old.nativeBuildInputs or [ ]);
    LDFLAGS = "${old.LDFLAGS or ""} -pthread";
  });

  s6 = (prev.s6.override { inherit (final) execline; }).overrideAttrs (old: {
    nativeBuildInputs = [ final.pkgsBuildBuild.pkg-config ] ++ (old.nativeBuildInputs or [ ]);
    LDFLAGS = "${old.LDFLAGS or ""} -pthread";
  });

  s6-rc = (prev.s6-rc.override { inherit (final) execline s6; }).overrideAttrs (old: {
    nativeBuildInputs = [ final.pkgsBuildBuild.pkg-config ] ++ (old.nativeBuildInputs or [ ]);
    LDFLAGS = "${old.LDFLAGS or ""} -pthread";
  });
}
