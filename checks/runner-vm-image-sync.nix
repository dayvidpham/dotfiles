# Verify microvm-runner-image-sync host/guest wiring, hardening, disabled fallback, and script behavior.
{ pkgs, desktopConfig, disabledConfig }:
let
  inherit (pkgs) lib;
  syncService = desktopConfig.systemd.services.microvm-runner-image-sync;
  syncCfg = syncService.serviceConfig;
  syncTimer = desktopConfig.systemd.timers.microvm-runner-image-sync;
  syncUnit = desktopConfig.systemd.units."microvm-runner-image-sync.service".unit;
  guestCfg = desktopConfig.microvm.vms.runner-vm-1.config.config;
  guestLoadHelper = guestCfg.system.build.runnerImageLoad;
  guestLoadUnit = guestCfg.systemd.units."runner-image-load.service".unit;
  disabledGuestCfg = disabledConfig.microvm.vms.runner-vm-1.config.config;
  imageShare = lib.findFirst (s: s.tag == "image") null guestCfg.microvm.shares;
  syncScript = syncCfg.ExecStart;
in
assert desktopConfig.CUSTOM.virtualisation.runner-vm.imageSync.enable;
assert desktopConfig.users.users ? runner-image-sync;
assert desktopConfig.users.users.runner-image-sync.isSystemUser;
assert syncCfg.Type == "oneshot";
assert syncCfg.User == "runner-image-sync";
assert syncCfg.Group == "runner-image-sync";
assert syncCfg.CacheDirectory == "microvm-runner-image-sync";
assert builtins.elem "HOME=/var/cache/microvm-runner-image-sync" syncCfg.Environment;
assert syncCfg.ProtectSystem == "strict";
assert syncCfg.ReadWritePaths == [ "/var/lib/runner-vm/image" ];
assert syncCfg.PrivateTmp;
assert syncCfg.ProtectHome;
assert syncCfg.NoNewPrivileges;
assert syncCfg.PrivateDevices;
assert syncCfg.ProtectKernelTunables;
assert syncCfg.ProtectKernelModules;
assert syncCfg.ProtectControlGroups;
assert syncCfg.RestrictSUIDSGID;
assert syncCfg.RestrictNamespaces;
assert syncCfg.LockPersonality;
assert syncCfg.MemoryDenyWriteExecute;
assert syncCfg.CapabilityBoundingSet == "";
assert syncTimer.timerConfig.OnBootSec == "1min";
assert syncTimer.timerConfig.OnUnitActiveSec == "5min";
assert builtins.elem "d /var/lib/runner-vm/image 0755 runner-image-sync runner-image-sync -" desktopConfig.systemd.tmpfiles.rules;
assert lib.sort lib.lessThan (map (s: s.tag) guestCfg.microvm.shares) == [ "cache" "image" "jit" ];
assert imageShare != null && imageShare.readOnly && imageShare.proto == "virtiofs" && imageShare.mountPoint == "/run/runner-image";
assert builtins.elem "ro" guestCfg.fileSystems."/run/runner-image".options;
assert lib.hasInfix (builtins.unsafeDiscardStringContext "${guestLoadHelper}/bin/runner-image-load") (builtins.unsafeDiscardStringContext guestCfg.systemd.services.runner-image-load.script);
assert !(disabledConfig.systemd.services ? microvm-runner-image-sync);
assert !(disabledConfig.systemd.timers ? microvm-runner-image-sync);
assert !(disabledConfig.users.users ? runner-image-sync);
assert lib.sort lib.lessThan (map (s: s.tag) disabledGuestCfg.microvm.shares) == [ "cache" "jit" ];
assert !(disabledGuestCfg.fileSystems ? "/run/runner-image");
assert !(lib.hasInfix "/run/runner-image/current" disabledGuestCfg.systemd.services.runner-image-load.script);
assert !(lib.hasInfix "runner-image-load" disabledGuestCfg.systemd.services.runner-image-load.script);
pkgs.runCommand "runner-vm-image-sync" {
  nativeBuildInputs = [ pkgs.python3 pkgs.bash pkgs.gnugrep ];
} ''
  test -x ${syncScript}
  test -x ${guestLoadHelper}/bin/runner-image-load

  # Verify hardening options render in the actual systemd unit file.
  unit_file="${syncUnit}/microvm-runner-image-sync.service"
  for line in \
    "User=runner-image-sync" \
    "Group=runner-image-sync" \
    "CacheDirectory=microvm-runner-image-sync" \
    "ProtectSystem=strict" \
    "ReadWritePaths=/var/lib/runner-vm/image" \
    "PrivateTmp=true" \
    "ProtectHome=true" \
    "NoNewPrivileges=true" \
    "PrivateDevices=true" \
    "ProtectKernelTunables=true" \
    "ProtectKernelModules=true" \
    "ProtectControlGroups=true" \
    "RestrictSUIDSGID=true" \
    "RestrictNamespaces=true" \
    "LockPersonality=true" \
    "MemoryDenyWriteExecute=true" \
    "CapabilityBoundingSet="; do
    grep -Fxq "$line" "$unit_file" || {
      echo "missing rendered unit line: $line" >&2
      cat "$unit_file" >&2
      exit 1
    }
  done
  grep -Fq 'HOME=/var/cache/microvm-runner-image-sync' "$unit_file" || {
    echo "missing HOME environment in rendered unit" >&2
    cat "$unit_file" >&2
    exit 1
  }

  python3 ${../modules/nixos/virtualisation/runner-vm/test-load-unit.py} "${guestLoadUnit}/runner-image-load.service"
  python3 ${../modules/nixos/virtualisation/runner-vm/test-image-sync.py} ${syncScript}
  python3 ${../modules/nixos/virtualisation/runner-vm/test-image-load.py} ${guestLoadHelper}/bin/runner-image-load
  touch "$out"
''
