# POKROV client

POKROV is the Android and Windows client for the managed POKROV service. The Flutter shell is shared. Each native host owns permissions and its installed VPN runtime.

On the first connection, the app keeps checking pending access until a route is ready or the user cancels. Auto gives a second eligible exit up to four seconds from the first confirmation. Two protocols or addresses on one server count as one exit. A ready manual server starts immediately.

Automatic bypass is enabled by default on the main screen. If a normal VPN connection fails, POKROV checks available bypass routes and uses one that passes the traffic check. Saved profiles let it do this while the profile API is unreachable. The client checks the active route when the network changes. Manual bypass selection is in the advanced settings.

- [AGENTS.md](AGENTS.md) sets working rules.
- [Repository map](docs/architecture/folder-structure.md) locates the code.
- [Document index](docs/README.md) links contracts and operating procedures.
- [Local setup](docs/architecture/bootstrap-workflow.md#local-setup) and [build scripts](scripts/README.md) explain development and packaging.
- [Release procedure](docs/operations/cutover-readiness.md) covers release checks and handoff.
