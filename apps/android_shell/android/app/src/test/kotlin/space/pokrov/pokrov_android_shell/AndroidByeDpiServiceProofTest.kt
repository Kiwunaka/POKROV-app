package space.pokrov.pokrov_android_shell

import java.io.ByteArrayInputStream
import java.io.DataInputStream
import java.io.IOException
import java.net.InetAddress
import java.net.ServerSocket
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicReference
import javax.net.ssl.SSLHandshakeException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class AndroidByeDpiServiceProofTest {
    @Test fun keepsNetworkWinnersAndForgetsOnlyTheFailedOwner() {
        val cache = AndroidByeDpiStrategyCache()
        val wifi = 11L
        val cell = 22L
        val previousOwner = Any()
        val currentOwner = Any()
        val cellOwner = Any()
        cache.remember(wifi, AndroidByeDpiStrategy.DISORDER, previousOwner)
        cache.remember(cell, AndroidByeDpiStrategy.DISORDER, cellOwner)
        assertEquals(AndroidByeDpiStrategy.DISORDER, cache.order(wifi).first())
        assertEquals(AndroidByeDpiStrategy.DISORDER, cache.order(cell).first())

        cache.remember(wifi, AndroidByeDpiStrategy.DISORDER, currentOwner)
        cache.forget(wifi, previousOwner)
        assertEquals(AndroidByeDpiStrategy.DISORDER, cache.order(wifi).first())
        cache.forget(wifi, currentOwner)
        assertEquals(AndroidByeDpiStrategy.OOB_TLS_RECORD, cache.order(wifi).first())
        assertEquals(AndroidByeDpiStrategy.DISORDER, cache.order(cell).first())

        cache.remember(wifi, AndroidByeDpiStrategy.DISORDER, currentOwner)
        cache.remember(33L, AndroidByeDpiStrategy.DISORDER, Any())
        assertEquals(AndroidByeDpiStrategy.OOB_TLS_RECORD, cache.order(cell).first())
        assertEquals(AndroidByeDpiStrategy.DISORDER, cache.order(wifi).first())
    }

    @Test fun acceptsLongHeadersButRejectsResponsesOverTheTotalLimit() {
        val longHeader = "Content-Security-Policy: " + "x".repeat(7900)
        val extraHeader = "X-Test: " + "x".repeat(400)
        val response = ByteArrayInputStream("$longHeader\r\n$extraHeader\r\n\r\n".toByteArray())
        readLocalDpiHttpHeaders("HTTP/1.1 200 OK".length, response::read)
        assertEquals(-1, response.read())

        val oversized = ByteArrayInputStream((("X-Test: " + "x".repeat(6000) + "\r\n").repeat(3) + "\r\n").toByteArray())
        assertThrows(IOException::class.java) {
            readLocalDpiHttpHeaders("HTTP/1.1 200 OK".length, oversized::read)
        }
    }

    @Test fun reportsSocksFailureWithoutPeerData() {
        val loopback = InetAddress.getByName("127.0.0.1")
        val peerFailure = AtomicReference<Throwable?>()
        val reasons = CopyOnWriteArrayList<String>()
        ServerSocket(0, 1, loopback).use { server ->
            lateinit var proof: AndroidByeDpiServiceProof
            val peer = Thread {
                try {
                    server.accept().use { socket ->
                        proof.reportClientFailure(-1, "uid_mismatch")
                        proof.reportClientFailure(socket.port, "uid_mismatch")
                        proof.reportClientFailure(socket.port, "uid_mismatch")
                        val input = DataInputStream(socket.getInputStream())
                        input.readFully(ByteArray(3))
                        socket.getOutputStream().write(byteArrayOf(5, 0))
                        input.readFully(ByteArray(10))
                        socket.getOutputStream().write(byteArrayOf(5, 8, 0, 1))
                    }
                } catch (failure: Throwable) {
                    peerFailure.set(failure)
                }
            }.apply { isDaemon = true; start() }
            proof = AndroidByeDpiServiceProof({ true }, { true }, { 3000 }) { reasons.add(it) }
            proof.use {
                assertFalse(it.run(server.localPort, "test.invalid", InetAddress.getByAddress(byteArrayOf(1, 2, 3, 4))))
            }
            peer.join(3000)
            assertFalse(peer.isAlive)
            assertNull(peerFailure.get())
        }
        assertEquals(listOf("proof_client=uid_mismatch",
            "proof_detail stage=socks_connect_reply family=ipv4 error=rejected socks_reply=8"), reasons)
        assertEquals("ssl_handshake", localDpiProofException(SSLHandshakeException("private peer data")))
        val proof = checkNotNull(AndroidLocalDpiDiagnostic.fromCode(reasons.last()))
        val record = AndroidOperationalRecord("2026-10-26T04:56:49.000Z", 1,
            AndroidOperationalEvent.LOCAL_DPI, proof.outcome, localDpi = proof).toJsonLine()
        assertTrue(record.contains("\"stage\":\"socks_connect_reply\""))
        assertTrue(record.contains("\"socks_reply\":8"))
        assertFalse(record.contains("1.2.3.4"))
        assertNull(AndroidLocalDpiDiagnostic.fromCode("${reasons.last()} target_ipv4=1.2.3.4"))

        val counters = AndroidLocalDpiDiagnostic.proofCounters(
            longArrayOf(1, 42, 43, 0, 1, 0, -1, -1, 2, -1, -1), passed = false,
        )
        val sample = AndroidOperationalRecord("2026-10-26T04:56:49.000Z", 2,
            AndroidOperationalEvent.LOCAL_DPI, counters.outcome, localDpi = counters).toJsonLine()
        assertTrue(sample.contains("\"upstream_tx\":43"))
        assertTrue(sample.contains("\"tcp_total_retrans\":2"))
        assertFalse(sample.contains("tcp_bytes_acked"))
    }
}
