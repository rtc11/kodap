package stackfixture

fun main() {
    val sleeper = Thread({ sleepInNativeCode() }, "kodap-stack-worker")
    sleeper.start()
    while (sleeper.state != Thread.State.TIMED_WAITING) Thread.yield()
    try {
        outerCall() // ENTRY_CALL
    } finally {
        sleeper.interrupt()
        sleeper.join()
    }
}

fun sleepInNativeCode() {
    try {
        Thread.sleep(60_000)
    } catch (_: InterruptedException) {
        // The main thread shuts the fixture down after the debug stop.
    }
}
