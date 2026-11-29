# Verify microvm-runner-image-sync host/guest wiring, disabled fallback, and script behavior.
{ pkgs, desktopConfig, disabledConfig }:
let
  inherit (pkgs) lib;
  syncService = desktopConfig.systemd.services.microvm-runner-image-sync;
  syncTimer = desktopConfig.systemd.timers.microvm-runner-image-sync;
  guestCfg = desktopConfig.microvm.vms.runner-vm-1.config.config;
  disabledGuestCfg = disabledConfig.microvm.vms.runner-vm-1.config.config;
  imageShare = lib.findFirst (s: s.tag == "image") null guestCfg.microvm.shares;
  syncScript = syncService.serviceConfig.ExecStart;
in
assert desktopConfig.CUSTOM.virtualisation.runner-vm.imageSync.enable;
assert syncService.serviceConfig.Type == "oneshot";
assert syncTimer.timerConfig.OnBootSec == "1min";
assert syncTimer.timerConfig.OnUnitActiveSec == "5min";
assert builtins.elem "d /var/lib/runner-vm/image 0755 root root -" desktopConfig.systemd.tmpfiles.rules;
assert lib.sort lib.lessThan (map (s: s.tag) guestCfg.microvm.shares) == [ "cache" "image" "jit" ];
assert imageShare != null && imageShare.readOnly && imageShare.proto == "virtiofs" && imageShare.mountPoint == "/run/runner-image";
assert builtins.elem "ro" guestCfg.fileSystems."/run/runner-image".options;
assert lib.hasInfix "/run/runner-image/current" guestCfg.systemd.services.runner-image-load.script;
assert !(disabledConfig.systemd.services ? microvm-runner-image-sync);
assert !(disabledConfig.systemd.timers ? microvm-runner-image-sync);
assert lib.sort lib.lessThan (map (s: s.tag) disabledGuestCfg.microvm.shares) == [ "cache" "jit" ];
assert !(disabledGuestCfg.fileSystems ? "/run/runner-image");
assert !(lib.hasInfix "/run/runner-image/current" disabledGuestCfg.systemd.services.runner-image-load.script);
pkgs.runCommand "runner-vm-image-sync" {
  nativeBuildInputs = [ pkgs.python3 pkgs.bash ];
} ''
  test -x ${syncScript}
  python3 ${../modules/nixos/virtualisation/runner-vm/test-image-sync.py} ${syncScript}
  touch "$out"
''
