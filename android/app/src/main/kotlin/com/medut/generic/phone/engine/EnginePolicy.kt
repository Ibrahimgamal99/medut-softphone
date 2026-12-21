package com.medut.generic.phone.engine

object EnginePolicy {
    fun outcome(incoming: Boolean, state: String, answered: Boolean, local: Boolean): String = when {
        answered -> "answered"
        incoming -> if (local) "declined" else "missed"
        state == "cancelled" || (local && state == "ended") -> "cancelled"
        else -> "failed"
    }

    fun line(requested: String?, automatic: String?, enabled: Collection<String>): String? =
        (requested ?: automatic)?.takeIf { it in enabled }

    fun queueStatus(registered: Boolean, event: String): String = when {
        event == "ended" -> "unknown" // The PBX announcement is not an acknowledgement.
        registered && event == "accepted" -> "pending"
        else -> "failed"
    }

    fun peer(raw: String): String {
        val address = raw.substringAfter('<').substringBefore('>').trim()
            .replace(Regex("(?i)^sips?:"), "").substringBefore(';').substringBefore('?').trim()
        val user = address.substringBefore('@')
        val number = Numbers.foldDigits(user)
        val key = if (Regex("[+0-9*#().\\s-]+").matches(number)) number.replace(Regex("[\\s().-]"), "") else user
        return if ('@' in address) "$key@" + address.substringAfter('@').lowercase() else key
    }
}

/** One generation per REFER, invalidated on refusal, cancellation or call end. */
class TransferAttempt {
    companion object {
        const val TIMEOUT_MS = 20_000L
    }
    private var generation = 0
    var waiting = false
        private set

    fun begin(): Int {
        waiting = false
        return ++generation
    }

    fun accept(ticket: Int) {
        if (ticket == generation) waiting = true
    }

    fun cancel() {
        waiting = false
        generation++
    }

    fun send(request: () -> Unit): Int {
        val ticket = begin()
        try {
            request()
        } catch (e: Exception) {
            cancel()
            throw e
        }
        accept(ticket)
        return ticket
    }

    fun pending(ticket: Int) = waiting && ticket == generation
}
