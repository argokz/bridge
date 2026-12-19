package dev.mostik

fun main() {
    for (size in listOf(0, 1, 24, 199, 200, 201, 501, 2048)) {
        val done = mutableSetOf<String>()
        val delivered = mutableListOf<Long>()
        repeat(size / 24 + 3) {
            var index = 0L
            val batch = mutableListOf<Long>()
            fillBatch(24, done, { if (index < size) ++index else null }) { id ->
                if (id == 13L || id == 25L) false else batch.add(id)
            }
            check(batch.size <= 24)
            delivered.addAll(batch)
            done.addAll(batch.map { it.toString() })
        }
        check(delivered == (1L..size.toLong()).filter { it != 13L && it != 25L })
    }
    println("MediaBatch OK")
}
