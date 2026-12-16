package variablefixture

var inspections = 0

open class Base(val inherited: Int = 7)

class Payload(val name: String, val age: Int) : Base() {
    var self: Payload? = null
    val computed: Int
        get() { inspections++; return 99 }

    override fun toString(): String { inspections++; return "must not run" }
}

fun absent(): Payload? = null

fun main(args: Array<String>) {
    val person = Payload("Robin", 30)
    person.self = person
    val nothing: Payload? = absent()
    val flag = args.isEmpty()
    val byteValue = (-4 + args.size).toByte()
    val shortValue = (-1234 + args.size).toShort()
    val intValue = -12345 + args.size
    val longValue = -9223372036854L + args.size
    val floatValue = -1.25f + args.size
    val doubleValue = 2.5 + args.size
    val charValue = (0x03a9 + args.size).toChar()
    val text = "Robin 🌍\n" + args.joinToString()
    val longText = "x".repeat(5000)
    val ints = IntArray(205) { it - 1 }
    val empty = emptyArray<String>()
    val objects = arrayOf<Any?>(person, text, null, ints)
    val counterBefore = inspections
    println("inspect here") // INSPECTION_BREAK
    check(inspections == counterBefore) { "Inspection executed application code" }
    println("inspection was read-only") // INSPECTION_AFTER
    check(person.age == 30 && nothing == null && flag && byteValue == (-4).toByte())
    check(shortValue == (-1234).toShort() && intValue == -12345 && longValue == -9223372036854L)
    check(floatValue == -1.25f && doubleValue == 2.5 && charValue == 'Ω')
    check(text.startsWith("Robin") && longText.length == 5000 && ints.size == 205)
    check(empty.isEmpty() && objects[0] === person)
}
