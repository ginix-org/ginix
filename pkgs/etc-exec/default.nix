{
  lib,
  pkgsStatic,
}:
# Static musl, like the security wrappers: it may run in the initrd, where
# the dynamic loader must not be assumed. Syscall-only C, so no Cargo.lock.
pkgsStatic.stdenv.mkDerivation {
  pname = "etc-exec";
  version = "0.1.0";

  dontUnpack = true;

  buildPhase = ''
    runHook preBuild
    $CC -O2 -Wall -Wextra -std=gnu11 -o etc-exec ${./etc-exec.c}
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/bin
    install -m755 etc-exec $out/bin/etc-exec
    runHook postInstall
  '';

  meta = {
    description = "run a command with a per-service /etc bind-mounted over /etc";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "etc-exec";
  };
}
