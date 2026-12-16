package launchfixture

typealias CompileOnlyMarker = compileonly.Provided

object Runner {
    @JvmStatic
    fun main(args: Array<String>) {
        val message = libraryMessage()
        val resource = checkNotNull(Runner::class.java.getResource("/message.txt")).readText().trim()
        println("CLASSPATH_OK|$message|$resource|${args.single()}|${System.getProperty("kodap.launch.test")}")
        val size = message.length // LAUNCH_BREAK
        check(size > 0)
    }
}
