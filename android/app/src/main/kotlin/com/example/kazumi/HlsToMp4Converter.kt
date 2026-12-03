package com.example.kazumi

import android.content.Context
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.media.MediaScannerConnection
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Remuxes downloaded HLS (M3U8) MPEG-TS segments into a standalone MP4 file
 * using Android's built-in MediaExtractor + MediaMuxer without re-encoding.
 * Falls back to a single merged TS file when MP4 muxing cannot accept a track.
 */
class HlsToMp4Converter(private val context: Context) : MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL = "com.predidit.kazumi/hls_converter"
        private const val TS_PACKET_SIZE = 188
        private const val TS_SYNC_BYTE: Byte = 0x47
        private const val INITIAL_BUFFER_BYTES = 2 * 1024 * 1024
        private const val MAX_BUFFER_BYTES = 16 * 1024 * 1024
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor: ExecutorService = Executors.newFixedThreadPool(2)

    private data class SegmentSpec(
        val path: String,
        val discontinuityGroup: Int,
        val keyPath: String?,
        val ivHex: String?,
        val sequence: Int
    )

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "convertToMp4" -> handleConvertToMp4(call, result)
            else -> result.notImplemented()
        }
    }

    private fun handleConvertToMp4(call: MethodCall, result: MethodChannel.Result) {
        val rawSegments = call.argument<List<Map<String, Any?>>>("segments")
        val tempDir = call.argument<String>("tempDir")
        val outputPath = call.argument<String>("outputPath")
        val fallbackTsPath = call.argument<String>("fallbackTsPath")

        if (rawSegments.isNullOrEmpty() || tempDir.isNullOrBlank() || outputPath.isNullOrBlank()) {
            result.error("INVALID_ARGS", "segments, tempDir and outputPath are required", null)
            return
        }

        val segments = rawSegments.mapNotNull { item ->
            val segPath = item["path"] as? String ?: return@mapNotNull null
            val group = (item["discontinuityGroup"] as? Number)?.toInt() ?: 0
            val keyPath = item["keyPath"] as? String
            val ivHex = item["ivHex"] as? String
            val sequence = (item["sequence"] as? Number)?.toInt() ?: 0
            SegmentSpec(segPath, group, keyPath, ivHex, sequence)
        }
        if (segments.isEmpty()) {
            result.error("INVALID_ARGS", "No valid segment paths supplied", null)
            return
        }

        executor.execute {
            val outcome = convertInternal(segments, File(tempDir), File(outputPath), fallbackTsPath?.let { File(it) })
            mainHandler.post {
                outcome.fold(
                    onSuccess = { payload -> result.success(payload) },
                    onFailure = { error ->
                        result.error("CONVERT_FAILED", error.message ?: "HLS conversion failed", null)
                    }
                )
            }
        }
    }

    private fun convertInternal(
        segments: List<SegmentSpec>,
        tempDir: File,
        outputFile: File,
        fallbackTsFile: File?
    ): Result<Map<String, String>> {
        val groupFiles = mutableListOf<File>()
        val tmpMp4File = File(tempDir, "remux_${System.nanoTime()}.mp4.tmp")
        try {
            if (!tempDir.exists()) tempDir.mkdirs()

            // Group contiguous segments by discontinuityGroup so timestamp resets
            // are handled cleanly while avoiding PES splits inside a group.
            val grouped = mutableListOf<MutableList<SegmentSpec>>()
            for (segment in segments) {
                val lastGroup = grouped.lastOrNull()
                if (lastGroup != null && lastGroup.first().discontinuityGroup == segment.discontinuityGroup) {
                    lastGroup.add(segment)
                } else {
                    grouped.add(mutableListOf(segment))
                }
            }

            val keyCache = mutableMapOf<String, ByteArray>()
            for ((index, group) in grouped.withIndex()) {
                val groupFile = File(tempDir, "group_${System.nanoTime()}_$index.ts")
                groupFiles.add(groupFile)
                BufferedOutputStream(FileOutputStream(groupFile), 256 * 1024).use { out ->
                    for (seg in group) {
                        val file = File(seg.path)
                        if (!file.exists()) continue
                        var bytes = file.readBytes()
                        if (bytes.isEmpty()) continue
                        if (!seg.keyPath.isNullOrBlank()) {
                            val keyBytes = keyCache.getOrPut(seg.keyPath) { File(seg.keyPath).readBytes() }
                            bytes = decryptAes128Cbc(bytes, keyBytes, seg.ivHex, seg.sequence)
                        }
                        val offset = findTsSyncOffset(bytes)
                        out.write(bytes, offset, bytes.size - offset)
                    }
                }
            }

            if (groupFiles.all { !it.exists() || it.length() == 0L }) {
                return Result.failure(IllegalStateException("All HLS segments are empty"))
            }

            val muxError = runCatching {
                remuxGroupFilesToMp4(groupFiles, tmpMp4File)
                if (!tmpMp4File.exists() || tmpMp4File.length() == 0L) {
                    throw IllegalStateException("Remuxed MP4 file is empty")
                }
                moveOrCopyFile(tmpMp4File, outputFile)
                scanMediaFile(outputFile, "video/mp4")
            }.exceptionOrNull()

            if (muxError == null) {
                return Result.success(mapOf("format" to "mp4", "path" to outputFile.absolutePath))
            }

            // Fallback: merge all decrypted/aligned TS groups into a single flat .ts file.
            if (fallbackTsFile != null) {
                return runCatching {
                    val tmpTsFile = File(tempDir, "merged_${System.nanoTime()}.ts.tmp")
                    try {
                        BufferedOutputStream(FileOutputStream(tmpTsFile), 256 * 1024).use { out ->
                            val buf = ByteArray(256 * 1024)
                            for (groupFile in groupFiles) {
                                if (!groupFile.exists() || groupFile.length() == 0L) continue
                                FileInputStream(groupFile).use { input ->
                                    while (true) {
                                        val read = input.read(buf)
                                        if (read <= 0) break
                                        out.write(buf, 0, read)
                                    }
                                }
                            }
                        }
                        if (!tmpTsFile.exists() || tmpTsFile.length() == 0L) {
                            throw IllegalStateException("Merged TS file is empty")
                        }
                        moveOrCopyFile(tmpTsFile, fallbackTsFile)
                        scanMediaFile(fallbackTsFile, "video/mp2t")
                        mapOf("format" to "ts", "path" to fallbackTsFile.absolutePath)
                    } finally {
                        if (tmpTsFile.exists()) tmpTsFile.delete()
                    }
                }
            }

            return Result.failure(muxError)
        } catch (e: Throwable) {
            return Result.failure(e)
        } finally {
            if (tmpMp4File.exists()) tmpMp4File.delete()
            for (groupFile in groupFiles) {
                if (groupFile.exists()) groupFile.delete()
            }
        }
    }

    private fun remuxGroupFilesToMp4(groupFiles: List<File>, outputMp4: File) {
        val muxer = MediaMuxer(outputMp4.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        var muxerStarted = false
        var writtenSamples = 0L

        // Map media category ("video" or "audio") -> muxer track index
        val categoryToMuxerTrack = mutableMapOf<String, Int>()
        val lastPtsByMuxerTrack = mutableMapOf<Int, Long>()
        var globalMaxPtsUs = 0L
        var buffer = ByteBuffer.allocate(INITIAL_BUFFER_BYTES)
        val bufferInfo = MediaCodec.BufferInfo()

        try {
            for ((groupIndex, groupFile) in groupFiles.withIndex()) {
                if (!groupFile.exists() || groupFile.length() == 0L) continue
                val extractor = MediaExtractor()
                try {
                    extractor.setDataSource(groupFile.absolutePath)
                    val extractorToMuxer = mutableMapOf<Int, Int>()
                    val muxerToCategory = mutableMapOf<Int, String>()

                    for (i in 0 until extractor.trackCount) {
                        val format = extractor.getTrackFormat(i)
                        val mime = format.getString(MediaFormat.KEY_MIME) ?: continue
                        val category = when {
                            mime.startsWith("video/") -> "video"
                            mime.startsWith("audio/") -> "audio"
                            else -> continue
                        }
                        if (groupIndex == 0) {
                            if (categoryToMuxerTrack.containsKey(category)) continue
                            try {
                                val muxTrack = muxer.addTrack(format)
                                categoryToMuxerTrack[category] = muxTrack
                                extractorToMuxer[i] = muxTrack
                                muxerToCategory[muxTrack] = category
                                extractor.selectTrack(i)
                            } catch (_: Exception) {
                                // Skip tracks whose codec/format is unsupported by MP4 MediaMuxer.
                            }
                        } else {
                            val existingMuxTrack = categoryToMuxerTrack[category] ?: continue
                            if (extractorToMuxer.values.contains(existingMuxTrack)) continue
                            extractorToMuxer[i] = existingMuxTrack
                            muxerToCategory[existingMuxTrack] = category
                            extractor.selectTrack(i)
                        }
                    }

                    if (groupIndex == 0) {
                        if (categoryToMuxerTrack.isEmpty()) {
                            throw IllegalStateException("No MP4-compatible tracks found in HLS stream")
                        }
                        muxer.start()
                        muxerStarted = true
                    }

                    if (extractorToMuxer.isEmpty()) continue

                    val groupStartTargetUs = if (groupIndex == 0) 0L else globalMaxPtsUs + 33_333L
                    var groupInitialPtsUs: Long? = null

                    while (true) {
                        val sampleTrack = extractor.sampleTrackIndex
                        if (sampleTrack < 0) break
                        val muxTrack = extractorToMuxer[sampleTrack]
                        if (muxTrack == null) {
                            extractor.advance()
                            continue
                        }

                        var sampleSize: Int
                        while (true) {
                            buffer.clear()
                            try {
                                sampleSize = extractor.readSampleData(buffer, 0)
                                break
                            } catch (e: IllegalArgumentException) {
                                val nextSize = buffer.capacity() * 2
                                if (nextSize > MAX_BUFFER_BYTES) throw e
                                buffer = ByteBuffer.allocate(nextSize)
                            }
                        }
                        if (sampleSize < 0) break

                        val rawPtsUs = extractor.sampleTime
                        if (rawPtsUs < 0) {
                            extractor.advance()
                            continue
                        }
                        if (groupInitialPtsUs == null) {
                            groupInitialPtsUs = rawPtsUs
                        }

                        var adjustedPtsUs = (rawPtsUs - groupInitialPtsUs) + groupStartTargetUs
                        if (adjustedPtsUs < 0L) adjustedPtsUs = 0L

                        val category = muxerToCategory[muxTrack]
                        val prevPts = lastPtsByMuxerTrack[muxTrack]
                        if (category == "audio" && prevPts != null && adjustedPtsUs <= prevPts) {
                            adjustedPtsUs = prevPts + 1L
                        }
                        lastPtsByMuxerTrack[muxTrack] = maxOf(prevPts ?: adjustedPtsUs, adjustedPtsUs)
                        if (adjustedPtsUs > globalMaxPtsUs) {
                            globalMaxPtsUs = adjustedPtsUs
                        }

                        val flags = extractor.sampleFlags
                        var codecFlags = 0
                        if ((flags and MediaExtractor.SAMPLE_FLAG_SYNC) != 0) {
                            codecFlags = codecFlags or MediaCodec.BUFFER_FLAG_KEY_FRAME
                        }
                        if ((flags and MediaExtractor.SAMPLE_FLAG_PARTIAL_FRAME) != 0) {
                            codecFlags = codecFlags or MediaCodec.BUFFER_FLAG_PARTIAL_FRAME
                        }

                        bufferInfo.offset = 0
                        bufferInfo.size = sampleSize
                        bufferInfo.presentationTimeUs = adjustedPtsUs
                        bufferInfo.flags = codecFlags

                        muxer.writeSampleData(muxTrack, buffer, bufferInfo)
                        writtenSamples++
                        extractor.advance()
                    }
                } finally {
                    extractor.release()
                }
            }

            if (!muxerStarted || writtenSamples == 0L) {
                throw IllegalStateException("No samples were written during MP4 remux")
            }
        } finally {
            if (muxerStarted) {
                try {
                    muxer.stop()
                } catch (_: Exception) {
                    // Ignore stop failures when aborting an incomplete mux.
                }
            }
            muxer.release()
        }
    }

    private fun decryptAes128Cbc(
        data: ByteArray,
        keyBytes: ByteArray,
        ivHex: String?,
        sequence: Int
    ): ByteArray {
        val iv = parseIv(ivHex, sequence)
        val keySpec = SecretKeySpec(keyBytes, "AES")
        val ivSpec = IvParameterSpec(iv)
        return try {
            val cipher = Cipher.getInstance("AES/CBC/PKCS5Padding")
            cipher.init(Cipher.DECRYPT_MODE, keySpec, ivSpec)
            cipher.doFinal(data)
        } catch (e: Exception) {
            if (data.size % 16 == 0) {
                val cipher = Cipher.getInstance("AES/CBC/NoPadding")
                cipher.init(Cipher.DECRYPT_MODE, keySpec, ivSpec)
                cipher.doFinal(data)
            } else {
                throw e
            }
        }
    }

    private fun parseIv(ivHex: String?, sequence: Int): ByteArray {
        if (!ivHex.isNullOrBlank()) {
            val cleaned = ivHex.trim().removePrefix("0x").removePrefix("0X").padStart(32, '0')
            if (cleaned.length >= 32) {
                val tail = cleaned.substring(cleaned.length - 32)
                val out = ByteArray(16)
                for (i in 0 until 16) {
                    out[i] = tail.substring(i * 2, i * 2 + 2).toInt(16).toByte()
                }
                return out
            }
        }
        return ByteBuffer.allocate(16)
            .putLong(0L)
            .putLong(sequence.toLong())
            .array()
    }

    /**
     * Finds the start of MPEG-TS packets (0x47 sync byte spaced every 188 bytes)
     * to strip fake PNG/JPEG headers used by some anime CDNs.
     */
    private fun findTsSyncOffset(bytes: ByteArray): Int {
        if (bytes.size < TS_PACKET_SIZE) return 0
        // Leave fMP4 segments untouched.
        if (bytes.size >= 8 &&
            bytes[4] == 'f'.code.toByte() &&
            bytes[5] == 't'.code.toByte() &&
            bytes[6] == 'y'.code.toByte() &&
            bytes[7] == 'p'.code.toByte()
        ) {
            return 0
        }
        if (bytes[0] == TS_SYNC_BYTE &&
            bytes[TS_PACKET_SIZE] == TS_SYNC_BYTE
        ) {
            return 0
        }
        val scanLimit = minOf(bytes.size - TS_PACKET_SIZE, 64 * 1024)
        for (i in 0 until scanLimit) {
            if (bytes[i] == TS_SYNC_BYTE && bytes[i + TS_PACKET_SIZE] == TS_SYNC_BYTE) {
                if (i + TS_PACKET_SIZE * 2 >= bytes.size ||
                    bytes[i + TS_PACKET_SIZE * 2] == TS_SYNC_BYTE
                ) {
                    return i
                }
            }
        }
        return 0
    }

    private fun moveOrCopyFile(source: File, destination: File) {
        destination.parentFile?.let { parent ->
            if (!parent.exists()) parent.mkdirs()
        }
        if (destination.exists()) {
            destination.delete()
        }
        if (source.renameTo(destination)) {
            return
        }
        FileInputStream(source).use { input ->
            FileOutputStream(destination).use { output ->
                val buf = ByteArray(256 * 1024)
                while (true) {
                    val read = input.read(buf)
                    if (read <= 0) break
                    output.write(buf, 0, read)
                }
                output.fd.sync()
            }
        }
        source.delete()
    }

    private fun scanMediaFile(file: File, mimeType: String) {
        try {
            MediaScannerConnection.scanFile(
                context,
                arrayOf(file.absolutePath),
                arrayOf(mimeType),
                null
            )
        } catch (_: Exception) {
            // Media scanning is best-effort.
        }
    }

    fun dispose() {
        executor.shutdownNow()
    }
}
