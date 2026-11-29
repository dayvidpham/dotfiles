# GitHub runner per-job microVM (guest side).
#
# Boots with the runner image already loaded, registers with a one-shot JIT
# config injected through a read-only virtiofs mount, runs exactly one job, and
# powers off. The shared cache directory is the only state that outlives the
# VM. Jobs get the guest's own podman socket for service and job containers.
{ config
, pkgs
, lib ? pkgs.lib
, ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.CUSTOM.virtualisation.runner-vm.guest;

  # The runner install lives on the slot disk at this path, and the runner
  # container mounts it at the same path. Jobs ask the guest's podman to bind
  # workspace, temp and externals paths into sibling containers, and podman
  # resolves those paths on the guest, so both sides must agree. The path is
  # identical in every VM: the Go build cache keys on source directories, so a
  # per-slot path would cache every package once per slot.
  runnerRoot = "/var/lib/containers/runner";
  diskImage = "${cfg.disksHostPath}/runner-vm-${toString cfg.slot}.img";

  # Load the synced runner image from the read-only share when available,
  # falling back to the baked Nix-store tarball if current is missing,
  # dangling, or fails to load. Only exits non-zero (powering off the slot)
  # if the fallback load also fails.
  runnerImageLoad = pkgs.writeShellApplication {
    name = "runner-image-load";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.podman
    ];
    text = ''
      set -euo pipefail

      synced_current="''${RUNNER_IMAGE_CURRENT:-/run/runner-image/current}"
      baked_image="''${RUNNER_IMAGE_BAKED:-${cfg.runnerImage}}"

      if [ -e "$synced_current" ]; then
        resolved="$(readlink -f "$synced_current")"
        echo "runner-image-load: loading synced image $(basename "$resolved") from $synced_current"
        if podman load -i "$resolved"; then
          exit 0
        fi
        echo "runner-image-load: failed to load synced image $(basename "$resolved"), falling back to baked image $(basename "$baked_image")" >&2
      elif [ -L "$synced_current" ]; then
        echo "runner-image-load: $synced_current is dangling, falling back to baked image $(basename "$baked_image")"
      else
        echo "runner-image-load: $synced_current missing, falling back to baked image $(basename "$baked_image")"
      fi

      echo "runner-image-load: loading baked image $(basename "$baked_image")"
      podman load -i "$baked_image"
    '';
  };

  # Copy only the server package's vendored upstream profile into the guest.
  # Check it against the same source's DefaultProfile before shipping it.
  runnerBuildSeccomp = pkgs.runCommand "runner-build-seccomp.json" {
    nativeBuildInputs = [ pkgs.go pkgs.jq ];
  } ''
    set -eu
    src=${config.virtualisation.podman.package.src}
    profile="$src/vendor/go.podman.io/common/pkg/seccomp/seccomp.json"
    if [ ! -f "$profile" ]; then
      echo "Podman ${config.virtualisation.podman.package.version}: missing vendored seccomp profile: $profile" >&2
      exit 1
    fi
    cat > "$TMPDIR/profile.go" <<'EOF'
    package main
    import (
      "encoding/json"
      "os"
      "go.podman.io/common/pkg/seccomp"
    )
    func main() {
      if err := json.NewEncoder(os.Stdout).Encode(seccomp.DefaultProfile()); err != nil { panic(err) }
    }
    EOF
    export CGO_ENABLED=0 GOPROXY=off GOSUMDB=off GOTOOLCHAIN=local
    export GOCACHE="$TMPDIR/go-cache" HOME="$TMPDIR"
    cd "$src"
    go run -mod=vendor "$TMPDIR/profile.go" > "$TMPDIR/generated.json"
    jq -e 'type == "object" and (.defaultAction | type == "string") and (.syscalls | type == "array")' "$profile" > /dev/null
    jq -S . "$profile" > "$TMPDIR/vendor.json"
    jq -S . "$TMPDIR/generated.json" > "$TMPDIR/default.json"
    cmp "$TMPDIR/vendor.json" "$TMPDIR/default.json"
    cp "$profile" "$out"
  '';
in
{
  options.CUSTOM.virtualisation.runner-vm.guest = {
    slot = mkOption {
      type = types.ints.positive;
      description = "Slot number this guest belongs to.";
    };
    vcpu = mkOption {
      type = types.int;
      default = 6;
      description = "Virtual CPUs.";
    };
    mem = mkOption {
      type = types.int;
      default = 4096;
      description = "Memory in MiB.";
    };
    mac = mkOption {
      type = types.str;
      description = "Locally administered MAC for the tap interface.";
    };
    cacheHostPath = mkOption {
      type = types.str;
      description = "Host cache directory shared read-write into the guest.";
    };
    jitHostPath = mkOption {
      type = types.str;
      description = "Host directory holding this slot's JIT config.";
    };
    disksHostPath = mkOption {
      type = types.str;
      description = "Host directory holding this slot's container-store disk image.";
    };
    imageSyncEnable = mkOption {
      type = types.bool;
      default = false;
      description = "Whether to mount the synced runner image share at /run/runner-image.";
    };
    imageHostPath = mkOption {
      type = types.str;
      default = "/var/lib/runner-vm/image";
      description = "Host directory holding synced runner image tarballs.";
    };
    runnerImage = mkOption {
      type = types.package;
      description = "Docker-archive tarball loaded into podman at boot.";
    };
    runnerImageName = mkOption {
      type = types.str;
      description = "Repository:tag the image is loaded as.";
    };
    diskSize = mkOption {
      type = types.ints.positive;
      default = 16384;
      description = ''
        Preallocated size in MiB of the slot's scratch disk. The host reserves
        this space before boot; existing larger images are never shrunk.
      '';
    };
    idleTimeoutSec = mkOption {
      type = types.ints.positive;
      default = 600;
      description = ''
        Seconds the runner may wait for its first job before the VM powers
        off. A cancelled assignment otherwise leaves a VM holding its memory
        forever, because the host cannot tell an idle runner from a busy one.
      '';
    };
  };

  config = {
    system.stateVersion = "25.11";
    system.build.runnerImageLoad = runnerImageLoad;
    networking.hostName = "runner-vm-${toString cfg.slot}";

    microvm = {
      hypervisor = "cloud-hypervisor";
      # The slot unit owns its image exclusively until the hypervisor starts.
      # It creates and preallocates the image itself; microvm.nix must not
      # auto-create a sparse one.
      #
      # The volume is scratch, so it is reformatted on every start (well under
      # a second). A filesystem damaged by an earlier failure, such as host
      # write errors, then cannot strand the slot in emergency mode at its next
      # boot.
      preStart = ''
        image=${lib.escapeShellArg diskImage}
        target=$(( ${toString cfg.diskSize} * 1024 * 1024 ))
        fallocate=${pkgs.util-linux}/bin/fallocate
        stat=${pkgs.coreutils}/bin/stat
        if [ -L "$image" ]; then
          echo "runner-vm: refusing symlink scratch image $image" >&2
          exit 1
        elif [ -e "$image" ] && [ ! -f "$image" ]; then
          echo "runner-vm: scratch image is not a regular file: $image" >&2
          exit 1
        fi
        # Creates a missing image and fills holes left by an older sparse image
        # or a previous trim. Larger images are never shrunk.
        if [ ! -e "$image" ] || [ "$("$stat" -c %s "$image")" -le "$target" ]; then
          "$fallocate" -l "$target" "$image" || {
            echo "runner-vm: not enough host space to preallocate $image (${toString cfg.diskSize} MiB)" >&2
            exit 1
          }
        fi
        # nodiscard: by default mkfs discards the whole device, which on a
        # regular file punches holes and undoes the preallocation above.
        ${pkgs.e2fsprogs}/bin/mkfs.ext4 -F -q -E nodiscard "$image" || {
          echo "runner-vm: failed to format scratch image $image" >&2
          exit 1
        }
      '';
      vcpu = cfg.vcpu;
      mem = cfg.mem;
      # AF_VSOCK enables the host unit's Type=notify: systemd in the guest
      # signals boot-readiness over vmm.notify_socket, so starting the unit
      # means the VM is actually usable, not just that the hypervisor was
      # exec'd. CIDs are host-unique; 0/1/2 are reserved.
      vsock.cid = 100 + cfg.slot;
      interfaces = [
        {
          type = "tap";
          id = "runner-vm-${toString cfg.slot}";
          inherit (cfg) mac;
        }
      ];
      shares = [
        {
          tag = "cache";
          source = cfg.cacheHostPath;
          mountPoint = "/var/cache/runner";
          proto = "virtiofs";
        }
        {
          tag = "jit";
          source = cfg.jitHostPath;
          mountPoint = "/run/jit";
          proto = "virtiofs";
          # Read-only at the server: even guest root cannot write back into the
          # host directory through a remount.
          readOnly = true;
        }
      ] ++ lib.optional cfg.imageSyncEnable {
        tag = "image";
        source = cfg.imageHostPath;
        mountPoint = "/run/runner-image";
        proto = "virtiofs";
        # Read-only at the server: even guest root cannot write back into the
        # host directory through a remount.
        readOnly = true;
      };
      # Container storage, the runner install, the workspace and job temp
      # files live on this scratch volume, not the tmpfs root: the runner image
      # alone is ~1.4 GiB uncompressed and the root is half the guest's RAM.
      # The host fully allocates it and formats it fresh before every boot.
      volumes = [
        {
          image = diskImage;
          mountPoint = "/var/lib/containers";
          size = cfg.diskSize;
          autoCreate = false;
        }
      ];
      # Boot as fast as possible; no console, no graphics.
      graphics.enable = false;
    };

    fileSystems."/var/cache/runner" = {
      device = "cache";
      fsType = "virtiofs";
      options = [ "nofail" "x-systemd.mount-timeout=10" ];
    };
    fileSystems."/var/lib/containers".autoResize = true;
    fileSystems."/run/jit" = {
      device = "jit";
      fsType = "virtiofs";
      options = [ "ro" "nofail" "x-systemd.mount-timeout=10" ];
    };
    fileSystems."/run/runner-image" = lib.mkIf cfg.imageSyncEnable {
      device = "image";
      fsType = "virtiofs";
      options = [ "ro" "nofail" "x-systemd.mount-timeout=10" ];
    };

    networking.useNetworkd = true;
    systemd.network.enable = true;
    # Physical links only: a container veth carries a link kind ("veth") and
    # must stay under podman/netavark's control. networkd detaches a link it
    # manages from a master its .network file does not name
    # (link_request_to_set_master() in networkd), which silently unplugs a
    # container veth from its podman bridge.
    systemd.network.networks."10-ether" = {
      matchConfig = {
        Type = "ether";
        Kind = "!*";
      };
      networkConfig = {
        DHCP = "yes";
        DNS = [ "1.1.1.1" "9.9.9.9" ];
      };
      linkConfig.RequiredForOnline = "routable";
    };

    # The shared cache, the read-only JIT directory, and (when imageSyncEnable is
    # set) the read-only synced image directory are the only host paths a job VM
    # may see. A new share would expose host state to untrusted job code, so
    # adding one must be a deliberate change to this assertion.
    assertions = [
      {
        assertion =
          let
            expected = if cfg.imageSyncEnable then [ "cache" "image" "jit" ] else [ "cache" "jit" ];
          in
          lib.sort lib.lessThan (map (s: s.tag) config.microvm.shares) == expected;
        message = "runner-vm guest: unexpected shares reaching job VM, found: "
          + lib.concatMapStringsSep ", " (s: s.tag) config.microvm.shares;
      }
    ];

    # The guest kernel ships netfilter as loadable modules and nothing inside
    # the guest loads them on demand, unlike a normal NixOS host. Without
    # nf_tables/nft_nat/nft_masq loaded, netavark cannot program container
    # networking: published service ports are unreachable and bridge-network
    # containers have no egress. The container pool never saw this because its
    # host kernel autoloads the modules.
    boot.kernelModules = [
      "nf_tables"
      "nf_nat"
      "nft_nat"
      "nft_masq"
      "nft_chain_nat"
      "nft_compat"
    ];

    # Route container traffic. The bridge network needs the kernel to forward
    # between the container bridge and the NIC. Without it, published service
    # ports answer "Host is unreachable" and bridge-network containers have no
    # egress, although pulls still work because those happen on the guest
    # itself. A normal host has forwarding on for other reasons; this guest
    # has no other reason.
    boot.kernel.sysctl = {
      "net.ipv4.ip_forward" = 1;
      "net.ipv4.conf.all.forwarding" = 1;
    };

    virtualisation.podman.enable = true;
    virtualisation.containers.enable = true;
    environment.etc."runner-build/seccomp.json".source = runnerBuildSeccomp;
    # The guest's own podman API, for services: and container: jobs. It runs
    # as guest root and controls only this VM's containers; the host's podman
    # socket never reaches a VM.
    systemd.sockets.podman.wantedBy = [ "sockets.target" ];

    # The runner image ships in the read-only Nix store; loading it costs a few
    # seconds per boot and removes every per-job registry pull.
    systemd.services.runner-image-load = {
      description = "Load the baked runner image into podman";
      wantedBy = [ "multi-user.target" ];
      requires = [ "systemd-growfs@var-lib-containers.service" ];
      after = [ "local-fs.target" "systemd-growfs@var-lib-containers.service" ]
        ++ lib.optional cfg.imageSyncEnable "run-runner-image.mount";
      # Power off if growth or image loading fails, so a slot cannot wedge.
      unitConfig.OnFailure = [ "poweroff.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # Podman's output goes to the guest console, which the host captures in
        # this machine's journal — a load failure is diagnosable from the host.
        StandardOutput = "journal+console";
        StandardError = "journal+console";
      };
      script = ''
        set -euo pipefail
        podman=${pkgs.podman}/bin/podman
        # The volume is scratch space; start from an empty store and runner
        # root so a slot never inherits a previous job's state. The host
        # preallocates the disk, so the freed blocks stay reserved to this slot;
        # do not trim here or the reservation becomes sparse again.
        rm -rf /var/lib/containers/storage ${runnerRoot}
      '' + (if cfg.imageSyncEnable then ''
        ${runnerImageLoad}/bin/runner-image-load
      '' else ''
        "$podman" load -i ${cfg.runnerImage}
      '') + ''
        # Copy the runner install out of the image to the shared-path runner
        # root (see runnerRoot).
        mnt="$("$podman" image mount ${cfg.runnerImageName})"
        cp -a "$mnt/home/runner" ${runnerRoot}
        "$podman" image unmount ${cfg.runnerImageName}
        mkdir -p ${runnerRoot}/tmp
      '';
    };

    # One job per VM: register with the injected JIT config, run, power off.
    systemd.services.runner-job = {
      description = "Run one GitHub Actions job and shut the VM down";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      requires = [ "runner-image-load.service" "podman.socket" ];
      after = [ "runner-image-load.service" "podman.socket" "network-online.target" "run-jit.mount" ];
      serviceConfig = {
        # exec, not oneshot: a oneshot wanted by multi-user holds boot
        # completion — and with it the host unit's Type=notify READY — until
        # the job finishes, so a start could never observe a ready VM. exec
        # reports started at spawn and the job keeps running.
        Type = "exec";
        # The JIT blob is read by systemd from the read-only share and handed
        # to this unit alone; it is single-use and consumed before any job
        # step runs.
        LoadCredential = "jit:/run/jit/jit-config";
        # Power off on every path, including a failed credential load, so a
        # slot can never wedge holding memory.
        ExecStopPost = "${pkgs.systemd}/bin/systemctl poweroff --no-block";
      };
      script = ''
        set -u
        mkdir -p /var/cache/runner/gomod /var/cache/runner/gobuild \
                 /var/cache/runner/tool
        if jit="$(cat "$CREDENTIALS_DIRECTORY/jit" 2>/dev/null)" && [ -n "$jit" ]; then
          # Host networking, like the container pool: the guest's resolver is
          # systemd-resolved's stub (127.0.0.53), which is unreachable from a
          # container's own network namespace, while the guest's DHCP/NAT path
          # already works.
          #
          # Temp files stay on the slot disk: the shared cache outlives the VM
          # and is visible to every later job, so nothing per-job belongs there.
          ${pkgs.podman}/bin/podman run --rm --name runner-job --user 0 \
            --network=host \
            -e RUNNER_ALLOW_RUNASROOT=1 \
            -e RUNNER_BUILD_SECCOMP_PROFILE=/etc/runner-build/seccomp.json \
            -e GOMODCACHE=/var/cache/runner/gomod \
            -e GOCACHE=/var/cache/runner/gobuild \
            -e AGENT_TOOLSDIRECTORY=/var/cache/runner/tool \
            -e TMPDIR=${runnerRoot}/tmp \
            -e DOCKER_HOST=unix:///var/run/docker.sock \
            -e CONTAINER_HOST=unix:///var/run/docker.sock \
            -v /var/cache/runner:/var/cache/runner \
            -v ${runnerRoot}:${runnerRoot} \
            -v /run/podman/podman.sock:/var/run/docker.sock \
            --entrypoint ${runnerRoot}/run.sh \
            ${cfg.runnerImageName} --jitconfig "$jit" || true
        fi
      '';
    };

    # A runner whose assignment was cancelled, or a VM booted as a replacement
    # for a job GitHub already failed, waits for work forever. The runner
    # writes a Worker log in its _diag directory when a job reaches it; with
    # none after the timeout, stop the job unit, whose stop path powers the VM
    # off.
    systemd.services.runner-idle-guard = {
      description = "Power off a runner VM that never receives a job";
      wantedBy = [ "runner-job.service" ];
      after = [ "runner-job.service" ];
      partOf = [ "runner-job.service" ];
      serviceConfig.Type = "exec";
      script = ''
        sleep ${toString cfg.idleTimeoutSec}
        if ! ls ${runnerRoot}/_diag/Worker_*.log >/dev/null 2>&1; then
          echo "no job started within ${toString cfg.idleTimeoutSec}s; stopping the runner"
          ${pkgs.systemd}/bin/systemctl stop runner-job.service
        fi
      '';
    };

    # Keep the guest minimal so the time to first job stays small.
    documentation.enable = false;
    systemd.services."getty@tty1".enable = false;
    services.openssh.enable = false;
    systemd.services.systemd-udev-settle.enable = false;
    systemd.services.NetworkManager-wait-online.enable = false;

    # The host captures this machine's serial console in the unit journal.
    # Forwarding the guest journal to the console is the only debugging channel
    # into a VM with no ssh, and it is what makes a wedged job diagnosable from
    # the host.
    services.journald.extraConfig = "ForwardToConsole=yes";
  };
}
