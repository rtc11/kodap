package sample

import kotlin.test.Test
import kotlin.test.assertEquals

class PersonTest {
    @Test
    fun personRetainsNameAndAge() {
        val person = Person("Robin", 30)
        assertEquals("Robin", person.name)
        assertEquals(30, person.age)
    }

    @Test
    fun copyLeavesOriginalUnchanged() {
        val original = Person("Robin", 30)
        val older = original.copy(age = 31)
        assertEquals(30, original.age)
        assertEquals(31, older.age)
        assertEquals(original.name, older.name)
    }
}
