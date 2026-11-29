#!/usr/bin/env python3
"""Script-level tests for microvm-runner-image-sync using PATH stubs."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

DIGEST_A = "a" * 64
DIGEST_B = "b" * 64
DIGEST_C = "c" * 64
REPO = "quay.io/peasant-labs/github-runner"


def make_stub_script(path: Path, body: str) -> None:
    bash = shutil.which("bash") or "/bin/sh"
    path.write_text(f"#!{bash}\nset -euo pipefail\n{body}\n")
    path.chmod(0o755)


def prepare_patched_sync_script(orig_script: Path, stub_dir: Path, dest: Path) -> None:
    text = orig_script.read_text()
    # writeShellApplication prepends runtimeInputs to PATH; inject stub_dir first
    # so curl/cosign/skopeo resolve to our test stubs while coreutils/grep/find stay real.
    patched, count = re.subn(
        r"^export PATH='([^']*)'",
        lambda m: f"export PATH='{stub_dir}:{m.group(1)}'",
        text,
        count=1,
        flags=re.MULTILINE,
    )
    if count != 1:
        patched, count = re.subn(
            r'^export PATH="([^"]*)"',
            lambda m: f'export PATH="{stub_dir}:{m.group(1)}"',
            text,
            count=1,
            flags=re.MULTILINE,
        )
    assert count == 1, f"failed to patch PATH in {orig_script}"
    dest.write_text(patched)
    dest.chmod(0o755)


def run_sync(script: Path, env: dict) -> subprocess.CompletedProcess:
    return subprocess.run([str(script)], env=env, capture_output=True, text=True, timeout=15)


def main() -> None:
    orig_script = Path(sys.argv[1])
    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        stub_dir = tmp_path / "stubs"
        stub_dir.mkdir()
        sync_dir = tmp_path / "sync"
        state_dir = tmp_path / "state"
        state_dir.mkdir()
        baked = tmp_path / "nix-baked.tar"
        baked.write_bytes(b"baked-tar-content")

        patched_script = tmp_path / "microvm-runner-image-sync"
        prepare_patched_sync_script(orig_script, stub_dir, patched_script)

        curl_payload = state_dir / "curl_payload.nix"
        curl_mode = state_dir / "curl_mode"
        cosign_mode = state_dir / "cosign_mode"
        skopeo_mode = state_dir / "skopeo_mode"
        call_log = state_dir / "calls.log"

        make_stub_script(
            stub_dir / "curl",
            f"""
echo "curl $*" >> {call_log}
mode="$(cat {curl_mode})"
if [ "$mode" != "ok" ]; then
  exit 22
fi
cat {curl_payload} > "$4"
""",
        )
        make_stub_script(
            stub_dir / "cosign",
            f"""
echo "cosign $*" >> {call_log}
mode="$(cat {cosign_mode})"
if [ "$mode" != "ok" ]; then
  exit 1
fi
""",
        )
        make_stub_script(
            stub_dir / "skopeo",
            f"""
echo "skopeo $*" >> {call_log}
mode="$(cat {skopeo_mode})"
if [ "$mode" = "fail" ]; then
  exit 1
fi
# Extract destination path from docker-archive:<path>:<tag>
dest="${{4#docker-archive:}}"
dest="${{dest%%:*}}"
if [ "$mode" = "empty" ]; then
  : > "$dest"
else
  printf 'tar-%s' "$mode" > "$dest"
fi
""",
        )

        base_env = os.environ.copy()
        base_env.update(
            {
                "SYNC_DIR": str(sync_dir),
                "BAKED_IMAGE": str(baked),
                "HOME": str(tmp_path / "home"),
            }
        )
        Path(base_env["HOME"]).mkdir()

        def set_modes(curl="ok", cosign="ok", skopeo="ok", payload=""):
            curl_mode.write_text(curl)
            cosign_mode.write_text(cosign)
            skopeo_mode.write_text(skopeo)
            curl_payload.write_text(payload)
            call_log.write_text("")

        # 1. Seed + initial sync (exactly one match)
        set_modes(payload=f'default = "{REPO}@sha256:{DIGEST_A}";\n')
        res = run_sync(patched_script, base_env)
        assert res.returncode == 0, res.stderr
        assert (sync_dir / "baked.tar").read_bytes() == b"baked-tar-content"
        assert os.readlink(sync_dir / "current") == f"sha256-{DIGEST_A}.tar"
        assert os.readlink(sync_dir / "previous") == "baked.tar"
        assert (sync_dir / f"sha256-{DIGEST_A}.tar").is_file()
        calls = call_log.read_text()
        assert "--certificate-identity" in calls
        assert "--certificate-oidc-issuer" in calls
        assert "skopeo --insecure-policy copy" in calls
        print("PASS seed and initial sync")

        # 2. Unchanged digest is a no-op (cosign and skopeo must not be called)
        set_modes(cosign="fail", skopeo="fail", payload=f'default = "{REPO}@sha256:{DIGEST_A}";\n')
        res = run_sync(patched_script, base_env)
        assert res.returncode == 0, res.stderr
        assert os.readlink(sync_dir / "current") == f"sha256-{DIGEST_A}.tar"
        calls = call_log.read_text()
        assert "cosign" not in calls and "skopeo" not in calls
        print("PASS unchanged digest no-op")

        # 3. Digest extraction failure cases leave current untouched
        extraction_cases = {
            "zero": ('default = "other";\n', "ok"),
            "two": (f'"{REPO}@sha256:{DIGEST_A}"\n"{REPO}@sha256:{DIGEST_B}"\n', "ok"),
            "malformed-short": (f'default = "{REPO}@sha256:{"a" * 63}";\n', "ok"),
            "malformed-long": (f'default = "{REPO}@sha256:{"a" * 65}";\n', "ok"),
            "malformed-nonhex": (f'default = "{REPO}@sha256:{"z" * 64}";\n', "ok"),
            "curl-fail": ("", "fail"),
        }
        for name, (payload, cmode) in extraction_cases.items():
            set_modes(curl=cmode, payload=payload)
            res = run_sync(patched_script, base_env)
            assert res.returncode != 0, f"{name} unexpectedly succeeded"
            assert os.readlink(sync_dir / "current") == f"sha256-{DIGEST_A}.tar"
            assert os.readlink(sync_dir / "previous") == "baked.tar"
            print(f"PASS extraction failure: {name}")

        # 4. Failed cosign verify leaves current untouched
        set_modes(cosign="fail", payload=f'default = "{REPO}@sha256:{DIGEST_B}";\n')
        res = run_sync(patched_script, base_env)
        assert res.returncode != 0
        assert os.readlink(sync_dir / "current") == f"sha256-{DIGEST_A}.tar"
        assert not (sync_dir / f"sha256-{DIGEST_B}.tar").exists()
        assert "skopeo" not in call_log.read_text()
        print("PASS failed cosign verify")

        # 5. Failed skopeo copy (exit 1 and empty archive) leaves current untouched
        for smode in ("fail", "empty"):
            set_modes(skopeo=smode, payload=f'default = "{REPO}@sha256:{DIGEST_B}";\n')
            res = run_sync(patched_script, base_env)
            assert res.returncode != 0
            assert os.readlink(sync_dir / "current") == f"sha256-{DIGEST_A}.tar"
            assert not (sync_dir / f"sha256-{DIGEST_B}.tar").exists()
            assert not list(sync_dir.glob(".tmp-*"))
            print(f"PASS failed skopeo copy ({smode})")

        # 6. Cleanup keeps current & previous (even if >60m old) and removes >60m unrelated tarballs only
        old_time = time.time() - 120 * 60
        new_time = time.time() - 30 * 60
        unrelated_old = sync_dir / f"sha256-{DIGEST_C}.tar"
        unrelated_new = sync_dir / "unrelated-new.tar"
        unrelated_old.write_bytes(b"old")
        unrelated_new.write_bytes(b"new")
        os.utime(unrelated_old, (old_time, old_time))
        os.utime(unrelated_new, (new_time, new_time))
        os.utime(sync_dir / f"sha256-{DIGEST_A}.tar", (old_time, old_time))
        os.utime(sync_dir / "baked.tar", (old_time, old_time))

        set_modes(payload=f'default = "{REPO}@sha256:{DIGEST_B}";\n')
        res = run_sync(patched_script, base_env)
        assert res.returncode == 0, res.stderr
        assert os.readlink(sync_dir / "current") == f"sha256-{DIGEST_B}.tar"
        assert os.readlink(sync_dir / "previous") == f"sha256-{DIGEST_A}.tar"
        assert (sync_dir / f"sha256-{DIGEST_B}.tar").exists()
        assert (sync_dir / f"sha256-{DIGEST_A}.tar").exists(), "previous target must be kept"
        assert unrelated_new.exists(), "tarball < 60m old must be kept"
        assert not unrelated_old.exists(), "unrelated tarball > 60m old must be removed"
        assert not (sync_dir / "baked.tar").exists(), "old baked.tar no longer current/previous must be removed"
        print("PASS cleanup policy")


if __name__ == "__main__":
    main()
