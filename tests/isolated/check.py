"""Run each complete offline driver suite with its sibling physically absent."""
from pathlib import Path
from shutil import copyfile
from subprocess import run
from tempfile import TemporaryDirectory
import sys

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes

ROOT = Path(__file__).resolve().parents[2]
BUILD = ROOT / ".raven"
BUILD.mkdir(exist_ok=True)


def copy_package(source, target):
    target.mkdir(parents=True)
    files = list(source.glob("*.odin"))
    if not files:
        raise ValueError(f"No Odin files in {source}")
    for file in files:
        copyfile(file, target / file.name)


def check(provider, sibling):
    with TemporaryDirectory(dir=BUILD, prefix=f"isolated-{provider}.") as tmp:
        work = Path(tmp)
        (work / ".raven").mkdir()
        for name in ("agent", "wire", "process", "vendor/raven/quint-odin",
                     provider, f"{provider}/tests/fixture", f"{provider}/replay"):
            copy_package(ROOT / name, work / name)
        (work / "consumer").mkdir()
        template = Path(__file__).with_name("main.odin.in").read_text()
        (work / "consumer/main.odin").write_text(template.replace("../selected", f"../{provider}"))

        def absent():
            if (work / sibling).exists() or (work / sibling).is_symlink():
                raise RuntimeError(f"unexpected {sibling} in {provider} checkout")

        def odin(*args):
            run(["odin", *args], cwd=work, check=True, timeout=180)

        absent()
        odin("build", "consumer", "-vet", "-out:probe")
        run([str(work / "probe")], cwd=work, check=True, timeout=10)
        odin("build", f"{provider}/tests/fixture", "-vet", f"-out:.raven/{provider}-fixture")
        odin("build", f"{provider}/replay", "-vet", "-vet-packages:main", "-out:.raven/replay")
        for opt in check_modes.select(["-debug", "-o:none"], ["-o:speed"]):
            odin("test", provider, "-vet", *opt, "-define:ODIN_TEST_THREADS=1",
                 "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-out:.raven/native")
        absent()

        # A regression in a test import must also be detected. Require the
        # compiler diagnostic to name the missing package, not just any failure.
        (work / provider / "negative_test.odin").write_text(
            f'package {provider}\nimport "../{sibling}"\n')
        probe = run(["odin", "check", provider, "-no-entry-point"], cwd=work,
                    capture_output=True, text=True, timeout=60)
        if probe.returncode != 1 or sibling not in probe.stderr:
            raise RuntimeError(f"test-only edge to {sibling} went undetected: {probe.stderr}")
        absent()
        print(f"{provider} standalone consumer, fixture, replay, tests and negative import OK", flush=True)


check("claude", "codex")
check("codex", "claude")
