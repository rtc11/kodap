package gradlefixture

data class Person(val name: String, val age: Int)

fun work(person: Person) {
    println(person.name) // LIB_BREAK
}
