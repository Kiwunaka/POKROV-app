package space.pokrov.pokrov_android_shell

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test

class PokrovWebSurfacePolicyTest {
    @Test
    fun cabinetCanReturnOnlyViaTheEmptyAppLink() {
        assertFalse(PokrovWebSurfacePolicy.initialUrlAllowed("pokrov://open/"))
        assertEquals(PokrovWebNavigationDecision.RETURN_TO_APP, PokrovWebSurfacePolicy.decision("pokrov://open/"))
        for (link in listOf("pokrov://open/?session=untrusted", "pokrov://open/#extra", "pokrov://telegram/")) {
            assertEquals(PokrovWebNavigationDecision.BLOCK, PokrovWebSurfacePolicy.decision(link))
        }
    }
}
