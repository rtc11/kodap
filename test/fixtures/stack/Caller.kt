package stackfixture

fun outerCall() {
    recursiveCall(2)
}

fun recursiveCall(depth: Int) {
    if (depth > 0) {
        recursiveCall(depth - 1)
    } else {
        stopHere()
    }
}
