# Smart Access DNS

## Ordinary VPN

On Android and Windows, automatic VPN DNS uses POKROV over TLS. The release
trust file supplies the numeric resolver address and certificate name to both
builds. Core 1.2.29 can retry a failed lookup through Quad9 over HTTPS inside
the same tunnel. A valid NXDOMAIN or a policy denial stays in force. With WARP
as the final exit, automatic DNS uses Quad9 directly inside WARP.

The Android resolver for tunnel peers and explicit direct routes stays on the
underlying network. Windows requires numeric tunnel peers and keeps system
lookups in the tunnel, including AWG. A filtered Android AWG peer, whitelist transport or signed
Smart Access grant retains its own resolver. Manual Quad9 uses its numeric
address and verified TLS name independently of the POKROV resolver.

## Smart Access

Smart Access reads the signed Platform routing catalog and provider policy. Ordinary connection keeps the signed VPN or block route if a Smart Access provider is unavailable, revoked or only covers part of the required service. A provider-specific check uses its separate signed scope. The [Platform catalog contract](../../../VPN/docs/architecture/routing-catalog-contract.md) owns publication and policy floors.

The client filters providers by signed host scope, entitled account and device session, OS, loaded Core capabilities and current network. Auto can select only a complete eligible scope. It does not treat a partial result as proof for another host. A denied or expired provider grant cannot broaden the current route.

The host verifies and binds the grant and passes the scoped runtime settings to Core. The managed DNS path is limited to the approved names and transport. The runtime keeps the approved resolver path and service egress bound to the corresponding settings. Expiry, drain and revocation stop affected flows. Client policy and native restrictions are reconciled against the same runtime after UI restart.

For operator validation, use an owned test account and verify the signed scope, current grant, native readback and an owned egress or explicitly in-scope service request. A signed provider entry, a control-plane response or an ordinary VPN smoke does not demonstrate provider traffic.
