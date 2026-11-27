# Ubuntu packages

The target is Ubuntu 24.04 amd64. Build `./cmd/pokrov-linuxd` and `./cmd/pokrov-cli` from the daemon module with its declared Go toolchain. Set the CLI version with `-ldflags '-X main.version=<version>'` and use the [matching Linux Core executable](../../../../POKROV-core/platform/linux/README.md).

To include the desktop app, build the GTK host with the project Flutter SDK and lockfile. Install the Flutter Linux build prerequisites plus `clang`, `lld-18`, `llvm-18` and `libsecret-1-dev`. Use `flutter build linux --release` with `POKROV_APP_VERSION` and `POKROV_BUILD_NUMBER` from the Linux pubspec.

Run `python3 apps/linux_shell/packaging/build-deb.py --cli <cli> --daemon <daemon> --core <core> --package-revision <revision> --output <directory>` from the client root. Add `--bundle <release-bundle>` to build the desktop package in the same run.

The assembler produces unsigned QA packages. For distribution, verify the detached signature of each signed package with `gpgv` and the [pinned package signing key](linux-packages-public.asc) before installing with `apt`.

Install the `pokrov-cli` deb by itself on Server. For the desktop app, pass both same-version debs to one `apt install` command. The CLI package owns the runtime and the systemd units. Install enables socket activation and the sleep hook. Upgrades preserve socket enablement. Upgrades and removal stop the owned units and wait for network restoration before replacing runtime files.
