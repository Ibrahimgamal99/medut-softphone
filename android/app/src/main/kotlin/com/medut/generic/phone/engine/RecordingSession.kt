package com.medut.generic.phone.engine

import java.io.File
import java.io.RandomAccessFile

/** Keep the first valid PCM WAV as the history file. A failed start, empty
 * recording or append must never replace it. */
class RecordingSession {
    var path = ""
        private set
    private var part: File? = null
    val active get() = part != null

    fun start(base: File, request: (String) -> Unit) {
        base.parentFile?.mkdirs()
        var target = base
        var i = 2
        while (target.path == path || target.exists()) {
            target = File(base.parentFile, "${base.nameWithoutExtension} (${i++}).wav")
        }
        request(target.path)
        part = target
    }

    fun finish() {
        val file = part ?: return
        part = null
        require(file.isFile)
        RandomAccessFile(file, "rw").use { source ->
            val format = header(source)
            val size = source.length()
            update(source, size)
            if (path.isEmpty()) {
                path = file.path
                return
            }
            RandomAccessFile(path, "rw").use { target ->
                require(header(target).contentEquals(format))
                val before = target.length()
                try {
                    source.seek(44)
                    target.seek(before)
                    val buffer = ByteArray(65536)
                    while (true) {
                        val n = source.read(buffer)
                        if (n < 0) break
                        target.write(buffer, 0, n)
                    }
                    update(target, before + size - 44)
                } catch (e: Exception) {
                    target.setLength(before)
                    update(target, before)
                    throw e
                }
            }
        }
        file.delete()
    }

    private fun header(f: RandomAccessFile): ByteArray {
        val h = ByteArray(44)
        f.readFully(h)
        fun tag(i: Int) = String(h, i, 4, Charsets.US_ASCII)
        require(f.length() > 44 && tag(0) == "RIFF" && tag(8) == "WAVE" && tag(36) == "data")
        require((28..31).any { h[it].toInt() != 0 })
        return h.copyOfRange(20, 36)
    }

    private fun update(f: RandomAccessFile, size: Long) {
        require(size == f.length() && size - 8 <= 0xffffffffL)
        for (offset in listOf(4L, 40L)) {
            f.seek(offset)
            f.writeInt(Integer.reverseBytes((size - offset - 4).toInt()))
        }
        f.fd.sync()
    }
}
