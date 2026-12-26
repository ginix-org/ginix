#!@sh@/bin/sh
set -eu

out="@out@"
localeArchive="@localeArchive@"
distroId="@distroId@"
installHook="@installHook@"
inhibitCheck="@inhibitCheck@"
logger="@logger@"
coreutils="@coreutils@"
servicesSwitch="@servicesSwitch@"

action="${1-}"

# if [[ -n "$localeArchive" ]]; then
#   export LOCALE_ARCHIVE="$localeArchive"
# fi

case "$action" in
  switch|boot|test)
    ;;
  *)
    cat >&2 <<EOF
Usage: $0 [switch|boot|test]

switch:       make the configuration the boot default and activate now
boot:         make the configuration the boot default
test:         activate the configuration, but don't make it the boot default
EOF
    exit 1
    ;;
esac

os_id=""
if [ -r /etc/os-release ]; then
  os_id=$(sed -n 's/^ID=//p' /etc/os-release | head -n 1 | tr -d '"')
fi
if [ ! -f /etc/NIXOS ] && [ "$os_id" != "$distroId" ]; then
  echo "This is not a NixOS installation!" >&2
  exit 1
fi

# mkdir -p -m 755 /run/harmonix
#
# # Acquire lock
# exec {lockfd}>/run/harmonix/switch-to-configuration.lock
# if ! flock -n "$lockfd"; then
#   echo "Could not acquire lock" >&2
#   exit 1
# fi

"$logger/bin/logger" -t harmonix "starting switch-to-configuration ($action)"

if [ "$action" != "boot" ] && [ "${NIXOS_NO_CHECK-}" != "1" ]; then
  if ! "$inhibitCheck" "$out"; then
    exit 1
  fi
fi

# install bootloader
if [ "$action" = "switch" ] || [ "$action" = "boot" ]; then
  if ! "$installHook" "$out"; then
    exit 1
  fi
fi

# sync filesystem
if [ "${NIXOS_NO_SYNC-}" != "1" ]; then
  "$coreutils/bin/sync" -f /nix/store || true
fi

if [ "$action" = "boot" ]; then
  exit 0
fi

"$logger/bin/logger" -t harmonix "switching to system configuration $out"
echo "activating the configuration..." >&2

res=0
if ! "$out/activate"; then
  res=2
fi

# Reconcile running services with the new ones. Empty when the backend cannot, which warns.
if [ -n "$servicesSwitch" ]; then
  if ! "$servicesSwitch"; then
    if [ "$res" -eq 0 ]; then
      res=3
    fi
  fi
else
  echo "this system's providers.services implementation cannot reconcile units in place; a reboot is needed to apply any change to them" >&2
fi

if [ "$res" -eq 0 ]; then
  "$logger/bin/logger" -t harmonix "finished switching to system configuration $out"
else
  "$logger/bin/logger" -t harmonix -p user.err "switching to system configuration $out failed (status $res)"
fi

exit "$res"
