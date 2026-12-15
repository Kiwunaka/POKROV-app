# Host privileges and native runtime

The Flutter shell owns user intent, candidate selection and presentation. The platform host owns OS permission, native process lifetime, network changes and delivery of bound results. The installed Core identifies its own capabilities. Both the host and Core must support a transport before the client can use it.

## Windows

The interactive process is unprivileged. An installed service owns the tunnel, routes, DNS and scoped cleanup. The service control channel is local and authenticated. Restrict commands and request sizes and bind them to the requesting local user and operation. With minimize-to-tray enabled, closing the window only hides it. Otherwise an active VPN offers the same two choices as the tray. Closing just the UI leaves the service session running. The tray command to disconnect and exit explicitly stops the VPN and reads fresh service state before closing. A failed or unconfirmed stop keeps the controls available for retry.

The service snapshots settings before applying its network transaction. On failure or stop it restores owned interface, address, route and DNS state. For ordinary profiles that use POKROV DNS, the service blocks direct traffic when staging the profile and uses the owned API mirror as the default reserve for egress checks. It blocks outbound LLMNR requests through WFP, including during boot while that protection remains enabled. If the startup DNS or TLS check times out, it retries once through the same protected tunnel. An interrupted start is resolved within that transaction before another owner can apply changes. A native result is applied only to the expected runtime, prepared profile and operation. A tray process or readiness check does not establish a usable VPN.

## Android

The OS grants VPN consent and the foreground VPN service owns the tunnel. It protects transport sockets and uses the captured physical network for bound routing and DNS. A change to that uplink invalidates the old traffic proof and any pending result from that network. After a failed periodic egress check, the service retries through the retained tunnel with increasing delays even when no new traffic arrives. It waits while offline and rechecks on a new uplink. Staging, start, stop, proof and state reattachment use the matching profile and service identity. Closing the Flutter UI does not transfer service ownership or cancel an otherwise valid active tunnel.

After ordinary VPN traffic is verified, Flutter can hand the Android service a set of fully assembled alternatives from the same authorized cache and route scope. The service keeps those alternatives and a device-scoped profile read grant in memory. After the UI engine detaches, a failed egress check can trigger an isolated Core probe and protected replacement. If no cached alternative works, the service can request fresh VLESS or Hysteria2 exits through the primary and backup APIs on the current uplink. It preserves local DNS, app scope and routing rules, respects the selected country and node, and probes the replacement before switching. A typed access denial invalidates reuse while retaining the TUN. The grant cannot renew the login session and is lost on service process exit. The service checks the active profile, network generation and grant deadline before replacement. Stop, invalidation and a new UI owner cancel pending selection. Only the selected profile is written to the existing private runtime store. A service-selected profile cannot be reused after its recovery deadline. Profiles requiring a separate bound start, signed app scope, local DPI, Smart Access, WARP or manual transport selection stay with their existing controllers.

## Other hosts

Linux's private daemon path uses a local authenticated boundary and a separate platform network transaction. Apple hosts use their own signing, entitlements and VPN permissions. These hosts are engineering/readiness paths. The [repository map](folder-structure.md) links the host-specific code.

## Signed route and transport enforcement

The shell chooses a compatible mode and supplies only the current verified policy and profile. Native prepare/start, stop, proof, restriction and renewal commands are bound to the admitted Core/runtime identity. Grants are valid only for the negotiated device, network, scope and lifetime. Store a pending proof with its binding and recheck native state after UI restart before presenting it as active. Late events cannot promote another attempt or overwrite a newer restriction. A permission error is distinct from a network or transport failure.

Report only closed status and failure fields. Raw profiles, network secrets, runtime command output and session credentials stay out of diagnostics and UI.
