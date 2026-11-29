#!/usr/bin/env python3
"""Script-level tests for microvm-runner-image-sync using PATH stubs."""
import json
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
DIGEST_D = "d" * 64
REPO = "quay.io/peasant-labs/github-runner"
IMAGE_NAME = "quay.io/peasant-labs/github-runner:pinned"
SIGNER = "https://github.com/peasant-labs/infra/.github/workflows/runner-image.yml@refs/heads/main"
ISSUER = "https://token.actions.githubusercontent.com"


def make_stub_script(path: Path, body: str) -> None:
    bash = shutil.which("bash") or "/bin/sh"
    path.write_text(f"#!{bash}\nset -euo pipefail\n{body}\n")
    path.chmod(0o755)


def prepare_patched_script(orig_script: Path, stub_dir: Path, dest: Path) -> None:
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


def read_calls(call_log: Path) -> list[list[str]]:
    text = call_log.read_text().strip()
    if not text:
        return []
    return [json.loads(line) for line in text.splitlines()]


def main() -> None:
    orig_script = Path(sys.argv[1])
    python = sys.executable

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
        prepare_patched_script(orig_script, stub_dir, patched_script)

        curl_payload = state_dir / "curl_payload.nix"
        curl_mode = state_dir / "curl_mode"
        cosign_mode = state_dir / "cosign_mode"
        skopeo_mode = state_dir / "skopeo_mode"
        call_log = state_dir / "calls.jsonl"

        log_cmd = (
            f'{python} -c \'import json, sys; '
            f'open(sys.argv[1], "a").write(json.dumps(sys.argv[2:]) + "\\n")\' '
            f'{call_log}'
        )

        make_stub_script(
            stub_dir / "curl",
            f"""
{log_cmd} curl "$@"
mode="$(cat {curl_mode})"
if [ "$mode" != "ok" ]; then
  exit 22
fi
out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o)
      out="$2"
      shift 2
      ;;
    -o*)
      out="${{1#-o}}"
      shift
      ;;
    *)
      shift
      ;;
  esac
done
if [ -n "$out" ]; then
  cat {curl_payload} > "$out"
else
  cat {curl_payload}
fi
""",
        )
        make_stub_script(
            stub_dir / "cosign",
            f"""
{log_cmd} cosign "$@"
if [ -z "${{HOME:-}}" ] || [ ! -d "$HOME" ] || [ ! -w "$HOME" ]; then
  echo "cosign stub: HOME must be a writable directory, got '${{HOME:-}}'" >&2
  exit 2
fi
mode="$(cat {cosign_mode})"
if [ "$mode" != "ok" ]; then
  exit 1
fi
""",
        )
        make_stub_script(
            stub_dir / "skopeo",
            f"""
{log_cmd} skopeo "$@"
mode="$(cat {skopeo_mode})"
if [ "$mode" = "fail" ]; then
  exit 1
fi
dest=""
for arg in "$@"; do
  case "$arg" in
    docker-archive:*)
      dest="${{arg#docker-archive:}}"
      dest="${{dest%%:*}}"
      ;;
  esac
done
if [ -z "$dest" ]; then
  echo "skopeo stub: missing docker-archive destination" >&2
  exit 2
fi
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

        # 0. Seed survives a sync failure on first run
        seed_fail_dir = tmp_path / "sync-seed-fail"
        seed_fail_env = base_env.copy()
        seed_fail_env["SYNC_DIR"] = str(seed_fail_dir)
        set_modes(curl="fail")
        res = run_sync(patched_script, seed_fail_env)
        assert res.returncode != 0
        assert (seed_fail_dir / "baked.tar").read_bytes() == b"baked-tar-content"
        assert os.readlink(seed_fail_dir / "current") == "baked.tar"
        assert not list(seed_fail_dir.glob(".tmp-*"))
        print("PASS seed survives sync failure")

        # 1. Seed + initial sync (exactly one match) with exact cosign/skopeo argument checks
        set_modes(payload=f'default = "{REPO}@sha256:{DIGEST_A}";\n')
        res = run_sync(patched_script, base_env)
        assert res.returncode == 0, res.stderr
        assert (sync_dir / "baked.tar").read_bytes() == b"baked-tar-content"
        assert os.readlink(sync_dir / "current") == f"sha256-{DIGEST_A}.tar"
        assert os.readlink(sync_dir / "previous") == "baked.tar"
        assert (sync_dir / f"sha256-{DIGEST_A}.tar").is_file()
        calls = read_calls(call_log)
        cosign_calls = [c for c in calls if c[0] == "cosign"]
        skopeo_calls = [c for c in calls if c[0] == "skopeo"]
        assert cosign_calls == [
            [
                "cosign",
                "verify",
                "--certificate-identity",
                SIGNER,
                "--certificate-oidc-issuer",
                ISSUER,
                f"{REPO}@sha256:{DIGEST_A}",
            ]
        ], cosign_calls
        assert len(skopeo_calls) == 1, skopeo_calls
        assert skopeo_calls[0][:2] == ["skopeo", "--tmpdir"] and skopeo_calls[0][2], skopeo_calls
        assert skopeo_calls[0][3:] == [
            "--insecure-policy",
            "copy",
            "--src-no-creds",
            f"docker://{REPO}@sha256:{DIGEST_A}",
            f"docker-archive:{sync_dir}/.tmp-sha256-{DIGEST_A}.tar:{IMAGE_NAME}",
        ], skopeo_calls
        print("PASS seed, initial sync, and exact cosign/skopeo args")

        # 2. Unchanged digest is a no-op AND still runs cleanup without deleting current/previous
        old_time = time.time() - 120 * 60
        new_time = time.time() - 30 * 60
        noop_old = sync_dir / f"sha256-{DIGEST_D}.tar"
        noop_new = sync_dir / "noop-new.tar"
        noop_old.write_bytes(b"noop-old")
        noop_new.write_bytes(b"noop-new")
        os.utime(noop_old, (old_time, old_time))
        os.utime(noop_new, (new_time, new_time))
        os.utime(sync_dir / f"sha256-{DIGEST_A}.tar", (old_time, old_time))
        os.utime(sync_dir / "baked.tar", (old_time, old_time))

        set_modes(cosign="fail", skopeo="fail", payload=f'default = "{REPO}@sha256:{DIGEST_A}";\n')
        res = run_sync(patched_script, base_env)
        assert res.returncode == 0, res.stderr
        assert os.readlink(sync_dir / "current") == f"sha256-{DIGEST_A}.tar"
        assert os.readlink(sync_dir / "previous") == "baked.tar"
        calls = read_calls(call_log)
        assert not [c for c in calls if c[0] in ("cosign", "skopeo")], calls
        assert (sync_dir / f"sha256-{DIGEST_A}.tar").exists(), "current must be kept on noop cleanup"
        assert (sync_dir / "baked.tar").exists(), "previous must be kept on noop cleanup"
        assert noop_new.exists(), "tarball < 60m old must be kept on noop cleanup"
        assert not noop_old.exists(), "unrelated tarball > 60m old must be removed on noop cleanup"
        noop_new.unlink()
        print("PASS unchanged digest no-op runs cleanup")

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
        assert not [c for c in read_calls(call_log) if c[0] == "skopeo"]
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

        # 6. Missing target file for current is re-synced
        (sync_dir / f"sha256-{DIGEST_A}.tar").unlink()
        assert os.path.islink(sync_dir / "current") and not (sync_dir / "current").exists()
        set_modes(payload=f'default = "{REPO}@sha256:{DIGEST_A}";\n')
        res = run_sync(patched_script, base_env)
        assert res.returncode == 0, res.stderr
        assert os.readlink(sync_dir / "current") == f"sha256-{DIGEST_A}.tar"
        assert (sync_dir / f"sha256-{DIGEST_A}.tar").stat().st_size > 0
        calls = read_calls(call_log)
        assert any(c[0] == "cosign" for c in calls) and any(c[0] == "skopeo" for c in calls)
        print("PASS missing current target is re-synced")

        # 7. Empty target file for current is re-synced without clobbering previous
        (sync_dir / f"sha256-{DIGEST_A}.tar").write_bytes(b"")
        assert (sync_dir / f"sha256-{DIGEST_A}.tar").stat().st_size == 0
        set_modes(payload=f'default = "{REPO}@sha256:{DIGEST_A}";\n')
        res = run_sync(patched_script, base_env)
        assert res.returncode == 0, res.stderr
        assert os.readlink(sync_dir / "current") == f"sha256-{DIGEST_A}.tar"
        assert os.readlink(sync_dir / "previous") == "baked.tar"
        assert (sync_dir / f"sha256-{DIGEST_A}.tar").stat().st_size > 0
        calls = read_calls(call_log)
        assert any(c[0] == "cosign" for c in calls) and any(c[0] == "skopeo" for c in calls)
        print("PASS empty current target is re-synced")

        # 8. Cleanup on update keeps current & previous (even if >60m old) and removes >60m unrelated tarballs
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
        print("PASS update cleanup policy")

        # 9. HOME unset falls back cleanly to a writable temporary HOME
        no_home_env = base_env.copy()
        no_home_env.pop("HOME", None)
        set_modes(payload=f'default = "{REPO}@sha256:{DIGEST_C}";\n')
        res = run_sync(patched_script, no_home_env)
        assert res.returncode == 0, res.stderr
        assert os.readlink(sync_dir / "current") == f"sha256-{DIGEST_C}.tar"
        print("PASS HOME unset fallback")


if __name__ == "__main__":
    main()
