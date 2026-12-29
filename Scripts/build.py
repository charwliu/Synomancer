#!/usr/bin/env python3
"""Reuse Xcode build caches and publish one verified result per workflow."""
import argparse
import fcntl
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / ".build"
QA = {
    "mouse": "Tools/FixedPageQA/mouse.sh",
    "kindle": "Tools/FixedPageQA/kindle.sh",
    "screen-marks": "Tools/FixedPageQA/screen-marks.sh",
    "motion": "Tools/FixedPageQA/motion.sh",
    "pdf": "Tests/run-pdf-independent.sh",
}


def prune(folder):
    latest = folder / "latest"
    keep = None
    if latest.is_symlink():
        keep = os.readlink(latest)
        if not re.fullmatch(r"run-[a-z0-9_]{8}", keep) or not latest.is_dir():
            raise RuntimeError(f"Invalid result link: {latest}")
    elif latest.exists():
        raise RuntimeError(f"Not a managed result link: {latest}")
    for path in folder.glob("run-*"):
        if (path.name != keep and not path.is_symlink() and
                re.fullmatch(r"run-[a-z0-9_]{8}", path.name) and (path / ".managed").is_file()):
            shutil.rmtree(path)


def run(name, action):
    folder = BUILD / "LastSuccess" / name
    if folder.resolve() != folder:
        raise RuntimeError(f"Refusing a redirected result directory: {folder}")
    folder.mkdir(parents=True, exist_ok=True)
    # Signed and unsigned releases use the same platform's DerivedData.
    lock_name = name.split("-unsigned")[0]
    with (folder.parent / f"{lock_name}.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        prune(folder)
        stage = Path(tempfile.mkdtemp(prefix="run-", dir=folder))
        (stage / ".managed").touch()
        link = folder / ".next"
        try:
            # Keep the lock if the driver exits while a child is still building.
            action(stage, lock.fileno())
            if link.is_symlink():
                link.unlink()
            link.symlink_to(stage.name)
            os.replace(link, folder / "latest")
        finally:
            prune(folder)
        print(f"Latest successful result: {folder / 'latest'}")


def release(platform, unsigned, offline, stage, fd):
    mac = platform == "mac"
    scheme = "Synomancer-Release" if mac else "Synomancer-iPad-Release"
    destination = "platform=macOS" if mac else "generic/platform=iOS"
    derived = BUILD / "DerivedData"
    if not mac:
        derived /= "iPad"
    packages = BUILD / "SourcePackages" / ("Mac" if mac else "iPad")
    command = ["xcodebuild", "-project", "Synomancer.xcodeproj", "-scheme", scheme,
               "-configuration", "Release", "-destination", destination,
               "-derivedDataPath", derived, "-clonedSourcePackagesDirPath", packages]
    if offline:
        command += ["-disableAutomaticPackageResolution", "-skipPackageUpdates"]
    if unsigned:
        command.append("CODE_SIGNING_ALLOWED=NO")
    elif (ROOT / "Configurations/Signing.local.xcconfig").is_file():
        command += ["-xcconfig", "Configurations/Signing.local.xcconfig"]
    for key in ("KS_BUILD", "KS_LLVM_ROOT", "KS_IOS_BUILD"):
        if os.environ.get(key):
            command.append(f"{key}={os.environ[key]}")
    subprocess.run(command + ["build"], cwd=ROOT, check=True, pass_fds=(fd,))
    product = derived / "Build/Products" / ("Release" if mac else "Release-iphoneos")
    app = stage / "Synomancer.app"
    subprocess.run(["cp", "-cR", product / app.name, app], check=True, pass_fds=(fd,))
    executable = app / ("Contents/MacOS/Synomancer" if mac else "Synomancer")
    if not executable.is_file() or not os.access(executable, os.X_OK):
        raise RuntimeError(f"Missing executable: {executable}")
    if not unsigned:
        subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("target", choices=["mac", "ipad", *QA])
    parser.add_argument("--unsigned", action="store_true")
    parser.add_argument("--offline", action="store_true")
    args, extra = parser.parse_known_args()
    if args.target in QA:
        if args.unsigned or args.offline:
            parser.error("--unsigned and --offline apply only to Release builds")

        def check(stage, fd):
            env = dict(os.environ, SYNOMANCER_QA_DIR=str(stage),
                       SYNOMANCER_QA_DD=str(BUILD / "DerivedData" / ("qa-" + args.target)))
            try:
                subprocess.run(["bash", QA[args.target], *extra], cwd=ROOT, env=env, check=True, pass_fds=(fd,))
            except subprocess.CalledProcessError:
                log = stage / "build.log"
                if log.is_file():
                    subprocess.run(["tail", "-80", log], stdout=sys.stderr)
                raise
        run(args.target, check)
    else:
        if extra:
            parser.error(f"Unknown arguments: {extra}")
        name = args.target + ("-unsigned" if args.unsigned else "")
        run(name, lambda stage, fd: release(args.target, args.unsigned, args.offline, stage, fd))


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        sys.exit(error.returncode)
