#!/usr/bin/env python3
"""Script-level tests for guest runner-image-load selection and fallback logic."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

DIGEST_A = "a" * 64


def make_stub_script(path: Path, body: str) -> None:
    bash = shutil.which("bash") or "/bin/sh"
    path.write_text(f"#!{bash}\nset -euo pipefail\n{body}\n")
    path.chmod(0o755)


def prepare_patched_script(orig_script: Path, stub_dir: Path, dest: Path) -> None:
    text = orig_script.read_text()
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
        share_dir = tmp_path / "share"
        share_dir.mkdir()
        baked = tmp_path / "baked-store-image.tar"
        baked.write_bytes(b"baked")
        fail_paths = tmp_path / "fail_paths.txt"
        call_log = tmp_path / "podman_calls.jsonl"

        patched_script = tmp_path / "runner-image-load"
        prepare_patched_script(orig_script, stub_dir, patched_script)

        log_cmd = (
            f'{python} -c \'import json, sys; '
            f'open(sys.argv[1], "a").write(json.dumps(sys.argv[2:]) + "\\n")\' '
            f'{call_log}'
        )
        make_stub_script(
            stub_dir / "podman",
            f"""
{log_cmd} podman "$@"
target=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -i)
      target="$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done
if grep -Fxq "$target" {fail_paths} 2>/dev/null; then
  echo "podman stub: simulated load failure for $target" >&2
  exit 1
fi
""",
        )

        def run_load(fail_for: list[Path] | None = None) -> subprocess.CompletedProcess:
            call_log.write_text("")
            fail_paths.write_text("\n".join(str(p) for p in (fail_for or [])) + "\n")
            env = os.environ.copy()
            env.update(
                {
                    "RUNNER_IMAGE_CURRENT": str(share_dir / "current"),
                    "RUNNER_IMAGE_BAKED": str(baked),
                }
            )
            return subprocess.run([str(patched_script)], env=env, capture_output=True, text=True, timeout=15)

        synced_tar = share_dir / f"sha256-{DIGEST_A}.tar"
        synced_tar.write_bytes(b"synced")
        current = share_dir / "current"
        current.symlink_to(synced_tar.name)

        # 1. Valid current loads synced tarball and does not touch baked
        res = run_load()
        assert res.returncode == 0, res.stderr
        assert read_calls(call_log) == [["podman", "load", "-i", str(synced_tar.resolve())]]
        assert synced_tar.name in res.stdout
        print("PASS guest load: current valid")

        # 2. Failed podman load on synced tarball falls back to baked and logs it
        res = run_load(fail_for=[synced_tar.resolve()])
        assert res.returncode == 0, res.stderr
        assert read_calls(call_log) == [
            ["podman", "load", "-i", str(synced_tar.resolve())],
            ["podman", "load", "-i", str(baked)],
        ]
        assert "failed to load synced image" in res.stderr
        assert baked.name in res.stderr and baked.name in res.stdout
        print("PASS guest load: synced load failure falls back to baked")

        # 3. Both synced and baked loads fail -> exits non-zero (triggers OnFailure=poweroff.target)
        res = run_load(fail_for=[synced_tar.resolve(), baked])
        assert res.returncode != 0
        assert read_calls(call_log) == [
            ["podman", "load", "-i", str(synced_tar.resolve())],
            ["podman", "load", "-i", str(baked)],
        ]
        print("PASS guest load: double failure exits non-zero")

        # 4. Dangling current symlink falls back to baked
        synced_tar.unlink()
        assert current.is_symlink() and not current.exists()
        res = run_load()
        assert res.returncode == 0, res.stderr
        assert read_calls(call_log) == [["podman", "load", "-i", str(baked)]]
        assert "dangling" in res.stdout and baked.name in res.stdout
        print("PASS guest load: current dangling falls back to baked")

        # 5. Missing current falls back to baked
        current.unlink()
        res = run_load()
        assert res.returncode == 0, res.stderr
        assert read_calls(call_log) == [["podman", "load", "-i", str(baked)]]
        assert "missing" in res.stdout and baked.name in res.stdout
        print("PASS guest load: current missing falls back to baked")


if __name__ == "__main__":
    main()
