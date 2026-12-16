package sample

data class Person(val name: String, val age: Int)

fun main() {
    val person = Person("Robin", 30)
    println("Hello, ${person.name}") // MAIN_BREAK: put a breakpoint here
    Worker.work(person); greet()
    println("Done")
}

object Worker {
    fun work(person: Person) {
        val nextAge = person.age + 1
        println("${person.name} turns $nextAge") // WORKER_BREAK
    }
}
