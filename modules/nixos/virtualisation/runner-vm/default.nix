# GitHub runner per-job microVMs (host side).
#
# Declares a fixed number of Cloud Hypervisor VM slots. The dispatcher writes a
# one-shot JIT config into a slot's directory and boots that slot; the guest
# runs exactly one job and powers off. Slots are recycled, so the guest is
# always fresh state while the shared cache directory survives.
{ config
, options
, pkgs
, lib ? pkgs.lib
, ...
}:
let
  cfg = config.CUSTOM.virtualisation.runner-vm;
  hasMicrovm = options ? microvm;
  slots = lib.range 1 cfg.count;

  # Locally administered MACs, one per slot.
  macFor = i: "02:00:00:00:01:${lib.fixedWidthString 2 "0" (lib.toLower (lib.toHexString i))}";

  imageSyncScript = pkgs.writeShellApplication {
    name = "microvm-runner-image-sync";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.cosign
      pkgs.curl
      pkgs.findutils
      pkgs.gnugrep
      pkgs.skopeo
    ];
    text = ''
      set -euo pipefail

      sync_dir="''${SYNC_DIR:-${cfg.imageHostPath}}"
      source_url="''${SOURCE_URL:-${cfg.imageSync.sourceUrl}}"
      baked_image="''${BAKED_IMAGE:-${cfg.runnerImage}}"
      runner_image_name="''${RUNNER_IMAGE_NAME:-${cfg.runnerImageName}}"
      image_signer="''${IMAGE_SIGNER:-${cfg.imageSync.imageSigner}}"
      image_signer_issuer="''${IMAGE_SIGNER_ISSUER:-${cfg.imageSync.imageSignerIssuer}}"

      mkdir -p "$sync_dir"
      work_tmp="$(mktemp -d)"
      cleanup_tmp() {
        rm -rf "$work_tmp"
        rm -f "$sync_dir"/.tmp-*.tar "$sync_dir"/.tmp-current-* "$sync_dir"/.tmp-previous-*
      }
      trap cleanup_tmp EXIT

      if [ -z "''${HOME:-}" ] || [ ! -w "''${HOME:-}" ]; then
        export HOME="$work_tmp"
      fi

      cleanup_old_tarballs() {
        local curr_keep=""
        local prev_keep=""
        if [ -L "$sync_dir/current" ]; then
          curr_keep="$(basename "$(readlink "$sync_dir/current")")"
        fi
        if [ -L "$sync_dir/previous" ]; then
          prev_keep="$(basename "$(readlink "$sync_dir/previous")")"
        fi

        while IFS= read -r -d "" old_tar; do
          local name
          name="$(basename "$old_tar")"
          if [ "$name" = "$curr_keep" ] || [ "$name" = "$prev_keep" ]; then
            continue
          fi
          rm -f "$old_tar"
          echo "cleanup: removed $name"
        done < <(find "$sync_dir" -maxdepth 1 -type f -name '*.tar' -mmin +60 -print0)
      }

      # Seed current with the baked image on first run so a slot never lacks an image.
      if [ ! -e "$sync_dir/current" ]; then
        if [ ! -f "$sync_dir/baked.tar" ]; then
          cp -f "$baked_image" "$sync_dir/.tmp-baked.tar"
          chmod 0644 "$sync_dir/.tmp-baked.tar"
          mv -f "$sync_dir/.tmp-baked.tar" "$sync_dir/baked.tar"
        fi
        tmp_seed="$sync_dir/.tmp-current-$$"
        ln -s "baked.tar" "$tmp_seed"
        mv -T "$tmp_seed" "$sync_dir/current"
        echo "seed: linked current -> baked.tar"
      fi

      src_file="$work_tmp/source.nix"
      if ! curl -fsSL "$source_url" -o "$src_file"; then
        echo "error: failed to fetch source from $source_url" >&2
        exit 1
      fi

      candidates="$(grep -oE 'quay\.io/peasant-labs/github-runner@sha256:[^"[:space:]]+' "$src_file" || true)"
      if [ -z "$candidates" ]; then
        echo "error: no imageRef digest found in $source_url" >&2
        exit 1
      fi
      match_count="$(printf '%s\n' "$candidates" | wc -l)"
      if [ "$match_count" -ne 1 ]; then
        echo "error: expected 1 imageRef digest, found $match_count" >&2
        exit 1
      fi
      if ! printf '%s\n' "$candidates" | grep -qE '^quay\.io/peasant-labs/github-runner@sha256:[0-9a-f]{64}$'; then
        echo "error: malformed imageRef digest: $candidates" >&2
        exit 1
      fi

      image_ref="$candidates"
      repo="''${image_ref%@*}"
      digest="''${image_ref#*@}"
      digest_hex="''${digest#sha256:}"
      target_name="sha256-''${digest_hex}.tar"

      current_target=""
      if [ -L "$sync_dir/current" ]; then
        current_target="$(readlink "$sync_dir/current")"
      fi

      if [ "$current_target" = "$target_name" ] && [ -s "$sync_dir/$target_name" ]; then
        echo "noop: current already points to $target_name"
        cleanup_old_tarballs
        exit 0
      fi

      if ! cosign verify \
        --certificate-identity "$image_signer" \
        --certificate-oidc-issuer "$image_signer_issuer" \
        "$image_ref" >/dev/null; then
        echo "error: cosign verification failed for $image_ref" >&2
        exit 1
      fi
      echo "verified: $image_ref"

      tmp_tar="$sync_dir/.tmp-''${target_name}"
      rm -f "$tmp_tar"
      if ! skopeo --tmpdir "$work_tmp" --insecure-policy copy --src-no-creds \
        "docker://''${repo}@''${digest}" \
        "docker-archive:''${tmp_tar}:''${runner_image_name}"; then
        rm -f "$tmp_tar"
        echo "error: skopeo copy failed for $image_ref" >&2
        exit 1
      fi
      if [ ! -s "$tmp_tar" ]; then
        rm -f "$tmp_tar"
        echo "error: copied archive is empty: $tmp_tar" >&2
        exit 1
      fi
      chmod 0644 "$tmp_tar"
      mv -f "$tmp_tar" "$sync_dir/$target_name"
      echo "copied: $target_name"

      if [ -n "$current_target" ] && [ "$current_target" != "$target_name" ]; then
        tmp_prev="$sync_dir/.tmp-previous-$$"
        ln -s "$current_target" "$tmp_prev"
        mv -T "$tmp_prev" "$sync_dir/previous"
        echo "previous: linked previous -> $current_target"
      fi

      tmp_curr="$sync_dir/.tmp-current-$$"
      ln -s "$target_name" "$tmp_curr"
      mv -T "$tmp_curr" "$sync_dir/current"
      echo "updated: linked current -> $target_name"

      cleanup_old_tarballs
    '';
  };
in
{
  options.CUSTOM.virtualisation.runner-vm = {
    enable = lib.mkEnableOption "GitHub runner per-job Cloud Hypervisor VMs";

    count = lib.mkOption {
      type = lib.types.ints.positive;
      default = 4;
      description = "Number of runner VM slots; bounds concurrent jobs.";
    };

    vm = {
      vcpu = lib.mkOption {
        type = lib.types.int;
        default = 6;
        description = "Virtual CPUs per runner VM.";
      };
      mem = lib.mkOption {
        type = lib.types.int;
        default = 8192;
        description = "Memory in MiB per runner VM.";
      };
      diskSize = lib.mkOption {
        type = lib.types.ints.positive;
        default = 16384;
        description = ''
          Preallocated size in MiB of each slot's scratch disk. The host
          reserves this space before boot; existing larger images are never
          shrunk.
        '';
      };
      idleTimeoutSec = lib.mkOption {
        type = lib.types.ints.positive;
        default = 600;
        description = "Seconds a runner VM waits for its first job before powering off.";
      };
    };

    limits = {
      cpuQuota = lib.mkOption {
        type = lib.types.str;
        default = "${toString (cfg.count * cfg.vm.vcpu * 100)}%";
        defaultText = lib.literalExpression ''"''${toString (count * vm.vcpu * 100)}%"'';
        description = "CPUQuota for the slice holding every runner VM and its virtiofsd daemons.";
      };
      memoryMax = lib.mkOption {
        type = lib.types.str;
        default = "${toString (cfg.count * (cfg.vm.mem + 512))}M";
        defaultText = lib.literalExpression ''"''${toString (count * (vm.mem + 512))}M"'';
        description = ''
          MemoryMax for the runner VM slice: every slot's guest memory plus
          hypervisor and virtiofsd overhead. Below that, the kernel OOM-kills a
          running VM.
        '';
      };
    };

    cacheHostPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/runner-vm/cache";
      description = "Shared host directory mounted read-write in every runner VM.";
    };

    jitHostPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/runner-vm/jit";
      description = "Parent directory holding one JIT directory per slot.";
    };

    disksHostPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/runner-vm/disks";
      description = "Host directory holding one container-store disk image per slot.";
    };

    imageHostPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/runner-vm/image";
      description = "Host directory holding synced runner image tarballs, shared read-only into every runner VM.";
    };

    imageSync = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Sync and cosign-verify updated runner image tarballs from upstream without a system switch.";
      };
      sourceUrl = lib.mkOption {
        type = lib.types.str;
        default = "https://raw.githubusercontent.com/peasant-labs/infra/main/modules/nixos/services/github-runner/default.nix";
        description = "URL of the Nix module containing the pinned imageRef default digest.";
      };
      interval = lib.mkOption {
        type = lib.types.str;
        default = "5min";
        description = "Systemd timer interval (OnUnitActiveSec) for checking upstream runner image updates.";
      };
      imageSigner = lib.mkOption {
        type = lib.types.str;
        default = "https://github.com/peasant-labs/infra/.github/workflows/runner-image.yml@refs/heads/main";
        description = "Expected Sigstore certificate identity (--certificate-identity) for cosign verification.";
      };
      imageSignerIssuer = lib.mkOption {
        type = lib.types.str;
        default = "https://token.actions.githubusercontent.com";
        description = "Expected Sigstore OIDC issuer (--certificate-oidc-issuer) for cosign verification.";
      };
    };

    runnerImageName = lib.mkOption {
      type = lib.types.str;
      default = "quay.io/peasant-labs/github-runner:pinned";
      description = "Repository:tag the baked image is loaded as inside the guest.";
    };

    runnerImage = lib.mkOption {
      type = lib.types.package;
      description = ''
        Docker-archive tarball of the signed runner image, loaded into the
        guest's podman before the job starts. Pin the digest and fill the
        output hash from the first build (see pkgs.dockerTools.pullImage).
      '';
      default = pkgs.dockerTools.pullImage {
        imageName = "quay.io/peasant-labs/github-runner";
        imageDigest = "sha256:fc97067dfc97109967176d664b601d2f94fb60596ea02b41f07d64ff589f7fa6";
        finalImageTag = "pinned";
        os = "linux";
        arch = "amd64";
        # Output hash of the fetched image tarball; re-fetched and re-hashed
        # whenever the digest or the dockerTools implementation changes.
        sha256 = "sha256-sJ4BoFi/jyYWGqf2ZNz80KQbTkWRqR0b2NdUVLScvHM=";
      };
    };

    network = {
      bridge = lib.mkOption {
        type = lib.types.str;
        default = "runner-br";
        description = "Host bridge carrying the runner tap interfaces.";
      };
      subnet = lib.mkOption {
        type = lib.types.str;
        default = "10.77.0";
        description = "Private /24 for the runner bridge; guests get DHCP from the host.";
      };
      externalInterface = lib.mkOption {
        type = lib.types.str;
        default = "enp8s0";
        description = "Upstream interface used for NAT.";
      };
    };

    bypassExitNode = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Keep runner guest traffic on the physical uplink when a Tailscale exit
        node is active. An exit node changes the host's default route and can
        route the bridge subnet into the tunnel; Tailscale forwards the host's
        own traffic but does not NAT packets arriving from the guest bridge, so
        those packets are dropped and the runner never reaches GitHub. The
        policy rules added here match the bridge before the exit node's
        catch-all rule, so the host keeps using the exit node while the guests
        use the normal uplink.
      '';
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      systemd.tmpfiles.rules = [
        "d ${cfg.cacheHostPath} 0755 root root -"
        "d ${cfg.jitHostPath} 0700 root root -"
        # The VM service runs as microvm:kvm (constants in microvm.nix) and
        # creates and opens its own volume image, so this directory must be
        # writable by that user. microvm.nix adjusts share sources itself;
        # volumes are outside that mechanism.
        "d ${cfg.disksHostPath} 0700 microvm kvm -"
      ] ++ map (i: "d ${cfg.jitHostPath}/runner-vm-${toString i} 0700 root root -") slots;
    }

    (lib.mkIf cfg.imageSync.enable {
      # Dedicated unprivileged user owns the synced image directory (0755) so the
      # microvm user cannot modify it while virtiofsd (running as root --readonly)
      # and the guest can still read the 0644 tarballs and relative symlinks.
      users.users.runner-image-sync = {
        isSystemUser = true;
        group = "runner-image-sync";
      };
      users.groups.runner-image-sync = {};

      systemd.tmpfiles.rules = [
        "d ${cfg.imageHostPath} 0755 runner-image-sync runner-image-sync -"
      ];

      systemd.services.microvm-runner-image-sync = {
        description = "Sync and verify GitHub runner VM container image";
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];
        serviceConfig = {
          Type = "oneshot";
          User = "runner-image-sync";
          Group = "runner-image-sync";
          CacheDirectory = "microvm-runner-image-sync";
          Environment = [ "HOME=/var/cache/microvm-runner-image-sync" ];
          ProtectSystem = "strict";
          ReadWritePaths = [ cfg.imageHostPath ];
          PrivateTmp = true;
          ProtectHome = true;
          NoNewPrivileges = true;
          PrivateDevices = true;
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectControlGroups = true;
          RestrictSUIDSGID = true;
          RestrictNamespaces = true;
          LockPersonality = true;
          MemoryDenyWriteExecute = true;
          CapabilityBoundingSet = "";
          ExecStart = "${imageSyncScript}/bin/microvm-runner-image-sync";
        };
      };

      systemd.timers.microvm-runner-image-sync = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "1min";
          OnUnitActiveSec = cfg.imageSync.interval;
          Unit = "microvm-runner-image-sync.service";
        };
      };
    })

    (lib.mkIf hasMicrovm {
      microvm.host.enable = true;

      microvm.vms = lib.listToAttrs (map (i: {
        name = "runner-vm-${toString i}";
        value = {
          inherit pkgs;
          # Slots are demand-started by the dispatcher; without this, systemd
          # boots all of them at boot and the pool holds four idle VMs (and
          # their memory) until the first job.
          autostart = false;
          config = { ... }: {
            imports = [ ./guest.nix ];
            CUSTOM.virtualisation.runner-vm.guest = {
              slot = i;
              inherit (cfg.vm) vcpu mem diskSize idleTimeoutSec;
              cacheHostPath = cfg.cacheHostPath;
              jitHostPath = "${cfg.jitHostPath}/runner-vm-${toString i}";
              disksHostPath = cfg.disksHostPath;
              imageHostPath = cfg.imageHostPath;
              imageSyncEnable = cfg.imageSync.enable;
              mac = macFor i;
              inherit (cfg) runnerImage runnerImageName;
            };
          };
        };
      }) slots);

      # Slots are per-job: when the guest powers off, the unit must stay
      # inactive so the dispatcher can reclaim it. The microvm.nix template
      # restarts always — right for long-lived VMs, a boot loop for one-shot
      # slots.
      #
      # Every VM and its virtiofsd daemons share one slice, the host-protection
      # ceiling for the pool (the container pool has the same kind of parent).
      systemd.services = lib.listToAttrs (lib.concatMap (i: [
        {
          name = "microvm@runner-vm-${toString i}";
          value.serviceConfig = {
            Restart = lib.mkForce "no";
            Slice = "runner-vm.slice";
          };
        }
        {
          name = "microvm-virtiofsd@runner-vm-${toString i}";
          value.serviceConfig.Slice = "runner-vm.slice";
        }
      ]) slots) // {
        # Keep runner traffic on the physical uplink even while a Tailscale exit
        # node is active. An exit node installs a catch-all policy rule
        # (`from all lookup 52` -> `default via tailscale0`) and can learn the
        # bridge subnet into that table, so guest packets would otherwise enter
        # the tunnel with a private source address. Tailscale forwards the
        # host's own traffic; it does not NAT traffic arriving from another
        # interface, so those packets are dropped and the runner never
        # registers.
        #
        # A lower priority number wins. These rules match the bridge before the
        # catch-all rule, so guest egress and host-to-guest traffic use `main`
        # (the physical default) while the host itself keeps using the exit
        # node. They sit below 5000 on purpose: Tailscale owns the 5200-5270
        # band and removes rules in it when it (re)configures routing.
        #
        # A oneshot with RemainAfterExit only runs at boot or when the
        # tailscaled UNIT restarts. Toggling an exit node changes the running
        # daemon's prefs without a unit restart, and Tailscale may then drop
        # these rules; the timer below re-applies them within 30 seconds.
        runner-vm-policy-routes = lib.mkIf cfg.bypassExitNode {
          description = "Keep GitHub runner VM traffic on the physical uplink";
          wantedBy = [ "multi-user.target" ];
          wants = [ "network-online.target" ];
          after = [ "network-online.target" "systemd-networkd.service" ]
            ++ lib.optional config.services.tailscale.enable "tailscaled.service";
          # Re-add the rules when Tailscale restarts and rewrites its own rules.
          partOf = lib.optional config.services.tailscale.enable "tailscaled.service";
          serviceConfig = {
            Type = "oneshot";
            # No RemainAfterExit: the timer must be able to start the unit
            # again. Starting an already-active unit would not re-run it.
            ExecStart = pkgs.writeShellScript "runner-vm-policy-routes" ''
              set -eu
              add_rule() {
                priority="$1"
                shift
                if ! ${pkgs.iproute2}/bin/ip rule show | grep -q "^''${priority}:"; then
                  ${pkgs.iproute2}/bin/ip rule add "$@" priority "$priority"
                fi
              }
              add_rule 1000 from ${cfg.network.subnet}.0/24 lookup main
              add_rule 1001 to ${cfg.network.subnet}.0/24 lookup main
              add_rule 1002 iif ${cfg.network.bridge} lookup main
            '';
          };
        };
      };

      # Toggling a Tailscale exit node changes the running daemon's prefs
      # without restarting tailscaled.service, so partOf= never fires. Re-run
      # the idempotent rule script every 30s; it only adds missing rules.
      systemd.timers.runner-vm-policy-routes = lib.mkIf cfg.bypassExitNode {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "30s";
          OnUnitInactiveSec = "30s";
          AccuracySec = "5s";
          Unit = "runner-vm-policy-routes.service";
        };
      };

      systemd.slices.runner-vm = {
        description = "Per-job GitHub runner VMs";
        sliceConfig = {
          CPUQuota = cfg.limits.cpuQuota;
          MemoryMax = cfg.limits.memoryMax;
        };
      };

      # Outbound-only networking: one bridge, a DHCP server for guests, and
      # NAT for everything behind it.
      # A bridge without an explicit MAC is created with a generated one, and the
      # generated address changes whenever networkd recreates the netdev. Pin it
      # so the bridge keeps one identity across reboots and rebuilds.
      systemd.network.netdevs."10-runner-vm-bridge".netdevConfig = {
        Kind = "bridge";
        Name = cfg.network.bridge;
        MACAddress = "02:00:00:00:00:01";
      };
      systemd.network.networks."10-runner-vm-bridge" = {
        matchConfig.Name = cfg.network.bridge;
        networkConfig = {
          DHCPServer = true;
          # The bridge has no carrier until a slot's tap attaches. Without this,
          # a reconfigure can leave the bridge up with no IPv4 address, which
          # takes the DHCP server and the guest route with it.
          ConfigureWithoutCarrier = true;
        };
        addresses = [ { Address = "${cfg.network.subnet}.1/24"; } ];
      };
      systemd.network.networks."11-runner-vm-taps" = {
        matchConfig.Name = "runner-vm-*";
        networkConfig.Bridge = cfg.network.bridge;
      };
      networking.firewall.allowedUDPPorts = [ 67 ];
      networking.nat = {
        enable = true;
        internalInterfaces = [ cfg.network.bridge ];
        externalInterface = cfg.network.externalInterface;
      };
    })
  ]);
}
