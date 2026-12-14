#!/usr/bin/env python3
"""Build the POKROV Ubuntu packages from amd64 Linux binaries."""

import argparse
from pathlib import Path
import re
import shutil
import subprocess
from tempfile import TemporaryDirectory


PACKAGING = Path(__file__).resolve().parent
CLIENT = PACKAGING.parents[2]


def require_amd64(parser, executable):
    try:
        with executable.open("rb") as stream:
            header = stream.read(20)
    except OSError:
        parser.error(f"Executable unavailable: {executable}")
    if header[:6] != b"\x7fELF\x02\x01" or header[18:20] != b"\x3e\x00":
        parser.error(f"Expected an amd64 ELF executable: {executable}")


def install(stage, source, target, mode=0o644):
    destination = stage / target
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source, destination)
    destination.chmod(mode)


def install_cli(stage, args):
    for source, target in (
        (args.cli, "usr/bin/pokrov-cli"),
        (args.daemon, "usr/lib/pokrov/pokrov-linuxd"),
        (args.core, "usr/lib/pokrov/pokrov-core"),
    ):
        install(stage, source, target, 0o755)
    for unit in ("pokrov-linuxd.service", "pokrov-linuxd.socket", "pokrov-linux-sleep.service"):
        install(stage, PACKAGING / "systemd" / unit, "usr/lib/systemd/system/" + unit)
    install(stage, PACKAGING / "polkit/space.pokrov.linux.policy",
            "usr/share/polkit-1/actions/space.pokrov.linux.policy")
    install(stage, CLIENT / "packages/app_shell/assets/licenses/native-go-NOTICES.txt",
            "usr/share/doc/pokrov-cli/native-go-NOTICES.txt")
    for hook in ("postinst", "prerm", "postrm"):
        install(stage, PACKAGING / "debian" / hook, "DEBIAN/" + hook, 0o755)


def install_desktop(stage, args):
    ui = stage / "usr/lib/pokrov/ui"
    shutil.copytree(args.bundle, ui, symlinks=True)
    for path in ui.rglob("*"):
        if path.is_file() and not path.is_symlink():
            path.chmod(0o755 if path == ui / "pokrov" else 0o644)
    (stage / "usr/bin").mkdir(parents=True)
    (stage / "usr/bin/pokrov").symlink_to("../lib/pokrov/ui/pokrov")
    install(stage, PACKAGING / "space.pokrov.linux.desktop",
            "usr/share/applications/space.pokrov.linux.desktop")
    install(stage, CLIENT / "packages/app_shell/assets/brand/pokrov_mark_256.png",
            "usr/share/icons/hicolor/256x256/apps/space.pokrov.linux.png")


def build_package(args, name, version, contents, control_fields):
    artifact = args.output / f"{name}_{version}_amd64.deb"
    if artifact.exists():
        raise SystemExit(f"Package already exists: {artifact}")
    with TemporaryDirectory(prefix=f".{name}-", dir=args.output) as directory:
        work = Path(directory)
        stage = work / "package"
        contents(stage, args)
        control = stage / "DEBIAN"
        control.mkdir(exist_ok=True)
        installed_size = sum(path.stat().st_size for path in stage.rglob("*")
                             if path.is_file() and not path.is_symlink()) // 1024
        (control / "control").write_text(
            f"Package: {name}\nVersion: {version}\nArchitecture: amd64\n"
            "Maintainer: POKROV <support@pokrov.space>\nSection: net\nPriority: optional\n"
            f"Installed-Size: {installed_size}\nHomepage: https://pokrov.space/\n"
            + control_fields, encoding="utf-8",
        )
        for path in (stage, *stage.rglob("*")):
            if path.is_dir() and not path.is_symlink():
                path.chmod(0o755)
        package = work / artifact.name
        subprocess.run(["dpkg-deb", "--root-owner-group", "--build", stage, package], check=True)
        package.rename(artifact)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", required=True, type=Path)
    parser.add_argument("--daemon", required=True, type=Path)
    parser.add_argument("--core", required=True, type=Path)
    parser.add_argument("--bundle", type=Path, help="Build the optional desktop package too")
    parser.add_argument("--package-revision", required=True, type=int)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    if args.package_revision < 1:
        parser.error("Package revision must be positive.")
    pubspec = (PACKAGING.parent / "pubspec.yaml").read_text(encoding="utf-8")
    match = re.search(r"^version: (\d+\.\d+\.\d+)\+(\d+)$", pubspec, re.M)
    if not match:
        parser.error("Linux pubspec must contain the client version and build number.")
    version = f"{match[1]}~beta.{match[2]}-{args.package_revision}"
    for executable in (args.cli, args.daemon, args.core):
        require_amd64(parser, executable)
    if args.bundle:
        require_amd64(parser, args.bundle / "pokrov")
        if not (args.bundle / "lib/libflutter_linux_gtk.so").is_file():
            parser.error("The desktop bundle must include the Flutter Linux engine.")

    args.output.mkdir(parents=True, exist_ok=True)
    build_package(
        args, "pokrov-cli", version, install_cli,
        "Depends: ca-certificates, systemd, systemd-resolved, nftables, iproute2\n"
        f"Breaks: pokrov (<< {version})\nReplaces: pokrov (<< {version})\n"
        "Description: POKROV VPN command-line client and system service\n"
        " Ubuntu 24.04 amd64, with NetworkManager or systemd-networkd.\n",
    )
    if args.bundle:
        build_package(
            args, "pokrov", version, install_desktop,
            f"Depends: pokrov-cli (= {version}), libc6 (>= 2.39), libstdc++6, "
            "libgtk-3-0t64, libsecret-1-0, polkitd, desktop-file-utils\n"
            "Recommends: gnome-keyring, policykit-1-gnome\n"
            "Description: POKROV VPN desktop client\n"
            " Flutter desktop client for Ubuntu 24.04 amd64.\n",
        )


if __name__ == "__main__":
    main()
