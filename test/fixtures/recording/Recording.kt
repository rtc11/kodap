package recording

private fun accumulate(seed: Int): Int {
    var total = seed
    for (index in 1..3) {
        total += index
    }
    return total
}

private fun recurse(depth: Int): Int {
    if (depth == 0) return 7
    val nested = recurse(depth - 1)
    return nested + depth
}

private fun sameLine(seed: Int): Int { var remaining = seed; while (remaining > 0) remaining--; return remaining }

private fun shutdownFromWorker() {
    val worker = Thread {
        Thread.sleep(1500)
        println("CONTROL SHUTDOWN")
        kotlin.system.exitProcess(0)
    }
    worker.isDaemon = true
    worker.start()
    while (true) Thread.yield() // CONTROL_SHUTDOWN_WAIT
}

fun main() {
    if (System.getProperty("kodap.recording.mode") == "shutdown") shutdownFromWorker()
    val large = 9007199254740993L
    val fractional = -0.0
    val café = 5
    val total = accumulate(café)
    val recursive = recurse(2)
    val loop = sameLine(3)
    check(total == 11 && recursive == 10)
    check(loop == 0)
    check(large > 0 && fractional.toRawBits() == Long.MIN_VALUE)
    println("RECORDED $total $recursive")
}
