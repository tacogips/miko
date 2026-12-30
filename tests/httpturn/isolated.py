"""Build and run the httpturn consumer and tests with only agent, wire and httpturn present.

usage: isolated.py
"""
from pathlib import Path
from shutil import copyfile
from subprocess import run
from tempfile import TemporaryDirectory
import os
import sys

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes

ROOT = Path(__file__).resolve().parents[2]
if not os.environ.get("RAVEN_RUN_DIR"):
    raise SystemExit("RAVEN_RUN_DIR is not set: run mise run test:httpturn")
BUILD = Path(os.environ["RAVEN_RUN_DIR"]).resolve()

ALLOWED = ("agent", "wire", "httpturn", "tests")
BANNED = ("process", "claude", "codex", "acp", "pi_rpc", "vendor")


def copy_package(source, target):
    target.mkdir(parents=True)
    files = list(source.glob("*.odin"))
    if not files:
        raise ValueError(f"No Odin files in {source}")
    for file in files:
        copyfile(file, target / file.name)


with TemporaryDirectory(dir=BUILD, prefix="isolated-httpturn.") as tmp:
    work = Path(tmp) / "src"
    out = Path(tmp) / "out"
    work.mkdir()
    out.mkdir()
    for name in ("agent", "wire", "httpturn", "tests/httpturn/consumer"):
        copy_package(ROOT / name, work / name)

    def only_allowed():
        # Build products such as debug symbol bundles hold no Odin sources and are not packages.
        present = sorted(p.name for p in work.iterdir()
                         if p.is_dir() and any(p.rglob("*.odin")))
        if any(name in BANNED for name in present) or any(name not in ALLOWED for name in present):
            raise RuntimeError(f"unexpected packages in the httpturn checkout: {present}")

    def odin(*args):
        run(["odin", *args], cwd=work, check=True, timeout=300)

    only_allowed()
    for opt in check_modes.modes():
        odin("build", "tests/httpturn/consumer", "-vet", f"-o:{opt}", f"-out:{out / ('consumer-' + opt)}")
        run([str(out / ("consumer-" + opt))], cwd=work, check=True, timeout=60)
    for opt in check_modes.select(["-debug", "-o:none"], ["-o:speed"]):
        odin("test", "httpturn", "-vet", *opt, "-define:ODIN_TEST_THREADS=1",
             "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{out / 'native'}")
    only_allowed()

    # A test only edge to a banned package must be detected by the compiler.
    (work / "httpturn" / "negative_test.odin").write_text('package httpturn\nimport "../process"\n')
    probe = run(["odin", "check", "httpturn", "-no-entry-point"], cwd=work,
                capture_output=True, text=True, timeout=60)
    if probe.returncode != 1 or "process" not in probe.stderr:
        raise RuntimeError(f"test-only edge to process went undetected: {probe.stderr}")
    print("httpturn isolated consumer, tests and negative import OK", flush=True)
