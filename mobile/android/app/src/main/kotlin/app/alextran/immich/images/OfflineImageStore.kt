package app.alextran.immich.images

import android.content.Context
import android.net.Uri
import app.alextran.immich.NativeBuffer
import app.alextran.immich.NativeByteBuffer
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.nio.channels.Channels
import java.security.MessageDigest
import java.util.TreeSet

/**
 * Permanent on-device copies of server thumbnails and previews, so they still show when the
 * server is unreachable and the HTTP cache has been cleared. Lives in filesDir, which Android
 * never clears on its own (unlike cacheDir).
 *
 * File layout: offline_images/<size>/<assetId>_<edited>_<hash of c param>
 * File format: [UTF mime type][image bytes]
 *
 * Size limit: each file has a score, stored as its lastModified time. Bulk downloads score a file
 * with the photo's date; viewing a photo scores it "now". When over the limit, the lowest scores
 * go first, so the store keeps the newest photos plus whatever was viewed recently (an LRU where
 * a photo's date counts as its first "use").
 */
object OfflineImageStore {
  const val MODE_OFF = 0
  const val MODE_THUMBNAILS = 1
  const val MODE_THUMBNAILS_AND_PREVIEWS = 2

  private const val PREFS = "offline_images"
  private const val KEY_MODE = "mode"
  private const val KEY_LIMIT = "limit_bytes"
  private val SIZES = setOf("thumbnail", "preview")

  private lateinit var root: File
  private lateinit var context: Context

  @Volatile
  var mode = MODE_OFF
    private set

  /** Maximum bytes to store; 0 = no limit (only the free-space reserve applies). */
  @Volatile
  var limitBytes = 0L
    private set

  private class Entry(val file: File, val size: Long, val score: Long)

  // In-memory index of the store, built lazily from disk. Guarded by `this`.
  private val entries = HashMap<String, Entry>()
  private val byScore = TreeSet<Entry>(compareBy<Entry>({ it.score }, { it.file.path }))
  private var total = 0L
  private var indexed = false

  enum class WriteResult { STORED, NO_ROOM, SKIPPED }

  fun initialize(context: Context) {
    if (::root.isInitialized) return
    this.context = context.applicationContext
    root = File(context.filesDir, "offline_images")
    val prefs = this.context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    mode = prefs.getInt(KEY_MODE, MODE_OFF)
    limitBytes = prefs.getLong(KEY_LIMIT, 0L)
  }

  // ponytail: settings persisted natively so images loaded before Dart finishes starting up follow them.
  fun setMode(value: Int) {
    mode = value
    context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putInt(KEY_MODE, value).apply()
  }

  fun setLimit(bytes: Long) {
    limitBytes = maxOf(bytes, 0L)
    context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putLong(KEY_LIMIT, limitBytes).apply()
    synchronized(this) {
      ensureIndex()
      evictUntilFits(0, Long.MAX_VALUE)
    }
  }

  /** The file for a thumbnail/preview URL, or null for any other URL (originals, videos, faces...). */
  fun fileFor(url: String): File? {
    val uri = try { Uri.parse(url) } catch (_: Exception) { return null }
    val segments = uri.pathSegments
    val i = segments.indexOf("assets")
    if (i < 0 || i + 2 >= segments.size || segments[i + 2] != "thumbnail") return null
    val id = segments[i + 1]
    val size = uri.getQueryParameter("size") ?: "thumbnail"
    if (size !in SIZES || id.contains('/') || id.contains("..")) return null
    val edited = uri.getQueryParameter("edited") ?: "true"
    val c = uri.getQueryParameter("c") ?: ""
    return File(File(root, size), "${id}_${edited}_${hash(c)}")
  }

  fun shouldStore(file: File) = when (mode) {
    MODE_THUMBNAILS_AND_PREVIEWS -> true
    MODE_THUMBNAILS -> file.parentFile?.name == "thumbnail"
    else -> false
  }

  /**
   * Whether a file with [score] could be stored, before spending a download on it: false when the
   * phone is low on space, or the store is full of files that all score at least as high.
   */
  /** False once the phone itself is full. The user's limit is the only reserve; with "No limit" this is the backstop. */
  fun phoneHasRoom(bytes: Long = 1) = root.parentFile!!.usableSpace >= bytes

  fun canStore(score: Long): Boolean = synchronized(this) {
    ensureIndex()
    total < effectiveLimit() || (byScore.isNotEmpty() && byScore.first().score < score)
  }

  /**
   * The user's limit, capped by what the phone can actually hold (free space + what we already use).
   * When the phone fills up, this makes new saves evict the oldest copies, exactly like hitting the
   * user's limit, instead of failing. Must be called holding the lock.
   */
  private fun effectiveLimit(): Long {
    val physical = total + root.parentFile!!.usableSpace
    return if (limitBytes == 0L) physical else minOf(limitBytes, physical)
  }

  /** Returns the stored bytes and mime type, or null if not stored. Caller owns the buffer. */
  fun read(file: File): Pair<NativeByteBuffer, String?>? {
    if (!file.isFile) return null
    return try {
      DataInputStream(FileInputStream(file).buffered()).use { input ->
        val mime = input.readUTF().ifEmpty { null }
        val length = (file.length() - 2 - mime.orEmpty().toByteArray().size).toInt()
        val buffer = NativeByteBuffer(maxOf(length, 1))
        try {
          val target = NativeBuffer.wrap(buffer.pointer, length)
          val channel = Channels.newChannel(input)
          while (target.hasRemaining()) {
            if (channel.read(target) == -1) throw java.io.EOFException()
          }
          buffer.advance(length)
          buffer to mime
        } catch (e: Exception) {
          buffer.free()
          throw e
        }
      }
    } catch (_: Exception) {
      synchronized(this) { remove(file) } // corrupt: drop it so the next load refetches
      null
    }
  }

  /** Marks every stored size of the asset behind [file] as used now, so eviction keeps it longest. */
  fun touch(file: File) {
    val id = file.name.substringBefore('_')
    val now = System.currentTimeMillis()
    synchronized(this) {
      ensureIndex()
      SIZES.forEach { size ->
        File(root, size).listFiles { f -> f.name.startsWith("${id}_") && !f.name.endsWith(".tmp") }?.forEach { f ->
          val old = entries[f.path] ?: return@forEach
          if (f.setLastModified(now)) {
            byScore.remove(old)
            Entry(f, old.size, now).also { entries[f.path] = it; byScore.add(it) }
          }
        }
      }
    }
  }

  /**
   * Copies the buffer to disk with [score], evicting lower-scored files to stay under the limit.
   * Never throws: a failed save must not break image loading.
   */
  fun write(file: File, buffer: NativeByteBuffer, mime: String?, score: Long): WriteResult {
    // A proxy or captive portal can answer 200 with an HTML page; never keep that forever.
    if (mime?.trim()?.startsWith("image/", ignoreCase = true) != true || buffer.offset == 0) {
      return WriteResult.SKIPPED
    }
    return try {
      synchronized(this) {
        ensureIndex()
        val header = 2 + mime.toByteArray().size
        val size = (header + buffer.offset).toLong()
        remove(file) // replacing: don't count the old copy
        if (!evictUntilFits(size, score)) return WriteResult.NO_ROOM

        val dir = file.parentFile!!.apply { mkdirs() }
        val tmp = File.createTempFile(file.name, ".tmp", dir)
        try {
          DataOutputStream(FileOutputStream(tmp).buffered()).use { out ->
            out.writeUTF(mime)
            out.flush()
            Channels.newChannel(out).write(NativeBuffer.wrap(buffer.pointer, buffer.offset))
          }
          tmp.setLastModified(score)
          if (!tmp.renameTo(file)) {
            tmp.delete()
            return WriteResult.SKIPPED
          }
        } catch (e: Exception) {
          tmp.delete()
          throw e
        }
        add(Entry(file, file.length(), score))
        WriteResult.STORED
      }
    } catch (_: Exception) {
      // Most likely the phone filled up mid-write (ENOSPC); report it so bulk downloads stop.
      if (phoneHasRoom(buffer.offset.toLong())) WriteResult.SKIPPED else WriteResult.NO_ROOM
    }
  }

  fun sizeBytes(): Long = synchronized(this) {
    ensureIndex()
    total
  }

  fun capacityBytes(): Long = root.parentFile!!.usableSpace + sizeBytes()

  fun clear(): Long = synchronized(this) {
    ensureIndex()
    val size = total
    root.deleteRecursively()
    entries.clear()
    byScore.clear()
    total = 0
    size
  }

  /** Deletes files whose asset id is not in [keepIds]. Returns the number deleted. */
  fun prune(keepIds: Set<String>): Long = synchronized(this) {
    ensureIndex()
    val doomed = entries.values.filter { it.file.name.substringBefore('_') !in keepIds }
    doomed.forEach { remove(it.file) }
    doomed.size.toLong()
  }

  /** Deletes the lowest-scored files until [incoming] more bytes fit. False if that would mean deleting a file scored >= [score]. */
  private fun evictUntilFits(incoming: Long, score: Long): Boolean {
    // Computed once: each eviction lowers `total` and raises free space by the same amount.
    val limit = effectiveLimit()
    if (incoming > limit) return false
    while (total + incoming > limit) {
      val lowest = byScore.firstOrNull() ?: return false
      if (lowest.score >= score) return false
      remove(lowest.file)
    }
    return true
  }

  private fun ensureIndex() {
    if (indexed) return
    if (root.exists()) {
      root.walkBottomUp().filter { it.isFile }.forEach { f ->
        if (f.name.endsWith(".tmp")) f.delete() else add(Entry(f, f.length(), f.lastModified()))
      }
    }
    indexed = true
  }

  private fun add(entry: Entry) {
    entries[entry.file.path] = entry
    byScore.add(entry)
    total += entry.size
  }

  private fun remove(file: File) {
    entries.remove(file.path)?.let {
      byScore.remove(it)
      total -= it.size
    }
    file.delete()
  }

  private fun hash(value: String): String {
    val digest = MessageDigest.getInstance("SHA-1").digest(value.toByteArray())
    return digest.take(8).joinToString("") { "%02x".format(it) }
  }
}
