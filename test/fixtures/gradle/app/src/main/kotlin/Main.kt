package gradlefixture

fun main(args: Array<String>) {
    java.nio.file.Files.writeString(java.nio.file.Path.of(System.getProperty("kodap.pidfile")), ProcessHandle.current().pid().toString())
    val person = Person("Robin", 30)
    println("${System.getProperty("kodap.configured")}: ${args.joinToString()}")
    work(person) // APP_BREAK
}
