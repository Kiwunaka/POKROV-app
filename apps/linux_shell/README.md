# POKROV for Ubuntu 24.04 x86-64

Install `pokrov-cli` for a server or a terminal-only setup. Install `pokrov` alongside it for the desktop app. See the [package guide](packaging/README.md).

The desktop app runs as the signed-in user and uses polkit for VPN changes. The CLI uses `sudo` for account and tunnel changes and keeps a host-encrypted session under `/var/lib/pokrov/cli`.

Create a device code in POKROV on a device that is already signed in. Run `sudo pokrov-cli login` and enter the code at the prompt. Use `sudo pokrov-cli servers` to list available servers, `sudo pokrov-cli connect` for automatic selection, or `sudo pokrov-cli connect <server>` to choose one. Use `pokrov-cli status`, `sudo pokrov-cli disconnect` and `sudo pokrov-cli logout` to manage the connection and session.

CLI connections route outbound traffic through the tunnel and preserve inbound SSH on port 22. For SSH on another port use `sudo pokrov-cli connect --ssh-port <port>`. Pass `--ssh-port 0` to disable the SSH exception.

Both packages use the same systemd-activated service and Core. The service owns the TUN, systemd-resolved DNS settings, routes and nftables rules. On Desktop it uses the NetworkManager checkpoint. On Server it leaves systemd-networkd in charge of the uplink. It restores its changes on disconnect and keeps a private recovery record while restoration is pending.
