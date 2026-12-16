package gradlefixture

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals

class PersonTest {
    @Test fun first() {
        markWorker()
        val person = Person("Robin", 30)
        assertEquals("Robin", person.name) // TEST_FIRST
    }

    @Test fun `second with spaces`() {
        markWorker()
        val person = Person("Robin", 31)
        assertEquals(31, person.age) // TEST_SECOND
    }
}

fun markWorker() {
    java.nio.file.Files.writeString(java.nio.file.Path.of(System.getProperty("kodap.pidfile")), ProcessHandle.current().pid().toString())
}
