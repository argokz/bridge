package dev.mostik

// CursorWindow pages through the provider. Only successful submissions consume capacity.
internal inline fun fillBatch(limit: Int, done: Set<String>, next: () -> Long?, enqueue: (Long) -> Boolean) {
    var remaining = limit
    while (remaining > 0) {
        val id = next() ?: break
        if (id.toString() !in done && enqueue(id)) remaining--
    }
}
