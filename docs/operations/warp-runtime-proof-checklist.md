# WARP connection check

For an initial automatic connection without WARP consent, return a WARP-only catalog followed by a ready VPN exit. Check that preparation stays active until the exit arrives or the user cancels. Only the approved VPN exit should be probed and started. Repeat in full tunnel and Russia Direct modes on Android and Windows.

The connection panel offers WARP, WARP over HTTPS (MASQUE/HTTP/2) and Psiphon. The loaded Core must advertise the selected transport. Each mode requires manual consent. MASQUE uses a separate local registration and direct bootstrap uses HTTPS DNS on the physical network. Cold helper probes run one at a time with a longer startup allowance.

When a change affects a connection helper, use the intended client package, Core and an eligible owned account. Establish the ordinary VPN state, select the helper and wait for the current runtime to report its owned egress proof. Verify traffic through the expected route. Turn the helper off and verify recovery to ordinary VPN. If a permission, registration or provider step fails, capture the closed result for that stage. Keep registration material and raw profiles private.
