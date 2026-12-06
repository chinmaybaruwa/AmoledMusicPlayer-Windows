#!/usr/bin/env bash
set -e

echo "Creating Windows desktop project structure..."
mkdir -p src/main/kotlin/com/amoled/musicplayer/desktop

cat << 'EOF' > settings.gradle.kts
pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
        maven("https://maven.pkg.jetbrains.space/public/p/compose/dev")
    }
}
dependencyResolutionManagement {
    repositories {
        google()
        mavenCentral()
        maven("https://maven.pkg.jetbrains.space/public/p/compose/dev")
    }
}
rootProject.name = "AmoledMusicPlayerDesktop"
EOF

cat << 'EOF' > gradle.properties
org.gradle.jvmargs=-Xmx2048m -Dfile.encoding=UTF-8
kotlin.code.style=official
EOF

cat << 'EOF' > build.gradle.kts
import org.jetbrains.compose.desktop.application.dsl.TargetFormat

plugins {
    kotlin("jvm") version "2.0.21"
    id("org.jetbrains.compose") version "1.7.1"
    id("org.jetbrains.kotlin.plugin.compose") version "2.0.21"
}

group = "com.amoled.musicplayer"
version = "1.0.0"

dependencies {
    implementation(compose.desktop.currentOs)
    implementation(compose.material3)
    implementation(compose.materialIconsExtended)

    // Native Windows audio playback (MP3, WAV, AAC, M4A)
    implementation("org.openjfx:javafx-base:21.0.5:win")
    implementation("org.openjfx:javafx-graphics:21.0.5:win")
    implementation("org.openjfx:javafx-media:21.0.5:win")

    // Metadata & embedded album cover art reader (MP3, FLAC, M4A, OGG, WAV)
    implementation("net.jthink:jaudiotagger:3.0.1")

    // Local Wi-Fi mDNS discovery compatible with Android NsdManager
    implementation("org.jmdns:jmdns:3.5.9")

    // JSON serialization & Coroutines
    implementation("com.google.code.gson:gson:2.11.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-core:1.9.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-swing:1.9.0")
}

kotlin {
    jvmToolchain(17)
}

compose.desktop {
    application {
        mainClass = "com.amoled.musicplayer.desktop.MainKt"

        nativeDistributions {
            targetFormats(TargetFormat.Exe, TargetFormat.Msi)
            packageName = "Music Player"
            packageVersion = "1.0.0"
            description = "AMOLED Offline Music Player with Wi-Fi Link"
            vendor = "AmoledMusic"
            modules("java.desktop", "java.logging", "java.naming", "java.sql", "jdk.unsupported")
        }
    }
}
EOF

cat << 'EOF' > src/main/kotlin/com/amoled/musicplayer/desktop/Models.kt
package com.amoled.musicplayer.desktop

data class Song(
    val path: String,
    val title: String,
    val artist: String,
    val durationMs: Long,
    val lastModified: Long,
    val fileName: String
) {
    fun normalizedKey(): String {
        val cleanTitle = title.trim().lowercase()
        val cleanArtist = artist.trim().lowercase()
        return if (cleanArtist.isNotBlank() && cleanArtist != "unknown artist") {
            "$cleanTitle|$cleanArtist"
        } else {
            cleanTitle
        }
    }
}

data class UserPlaylist(
    val id: String,
    val name: String,
    val songPaths: List<String>
)

enum class SortOption(val label: String) {
    TITLE_ASC("Title (A - Z)"),
    TITLE_DESC("Title (Z - A)"),
    DURATION_DESC("Longest First"),
    RECENT("Recently Added")
}

object RepeatMode {
    const val OFF = 0
    const val ONE = 1
    const val ALL = 2
}

data class LanDevice(
    val deviceId: String,
    val deviceName: String,
    val platform: String,
    val host: String,
    val port: Int
)

data class RemotePlaybackState(
    val title: String = "",
    val artist: String = "",
    val fileName: String = "",
    val isPlaying: Boolean = false,
    val positionMs: Long = 0L,
    val durationMs: Long = 0L,
    val shuffleEnabled: Boolean = false,
    val repeatMode: Int = RepeatMode.ALL
)

data class PortablePlaylist(
    val id: String,
    val name: String,
    val trackKeys: List<String>
)

data class LanPacket(
    val type: String,
    val senderId: String = "",
    val senderName: String = "",
    val senderPlatform: String = "windows",
    val title: String = "",
    val artist: String = "",
    val fileName: String = "",
    val isPlaying: Boolean = false,
    val positionMs: Long = 0L,
    val durationMs: Long = 0L,
    val shuffleEnabled: Boolean = false,
    val repeatMode: Int = RepeatMode.ALL,
    val favoriteKeys: List<String> = emptyList(),
    val playlists: List<PortablePlaylist> = emptyList()
)
EOF

cat << 'EOF' > src/main/kotlin/com/amoled/musicplayer/desktop/StorageHelper.kt
package com.amoled.musicplayer.desktop

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.toComposeImageBitmap
import com.google.gson.Gson
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.jaudiotagger.audio.AudioFileIO
import org.jaudiotagger.tag.FieldKey
import java.awt.image.BufferedImage
import java.io.ByteArrayInputStream
import java.io.File
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.logging.Level
import java.util.logging.Logger
import javax.imageio.ImageIO

data class AppStateData(
    val deviceId: String = "windows-${UUID.randomUUID().toString().take(8)}",
    val folderPath: String? = null,
    val favorites: List<String> = emptyList(),
    val playlists: List<UserPlaylist> = emptyList(),
    val volume: Float = 0.85f
)

object StorageHelper {
    private val gson = Gson()
    private val appDir = File(System.getProperty("user.home"), ".amoled_music_player").apply { mkdirs() }
    private val stateFile = File(appDir, "library_state.json")

    private val artCache = ConcurrentHashMap<String, ImageBitmap>()
    private val missingArtCache = ConcurrentHashMap<String, Boolean>()
    private val colorPairCache = ConcurrentHashMap<String, Pair<Color, Color>>()

    private val audioExtensions = setOf("mp3", "m4a", "aac", "wav", "flac", "ogg")

    init {
        Logger.getLogger("org.jaudiotagger").level = Level.OFF
    }

    private var cachedState: AppStateData = loadStateFromDisk()

    private fun loadStateFromDisk(): AppStateData {
        if (!stateFile.exists()) {
            val initial = AppStateData()
            saveStateToDisk(initial)
            return initial
        }
        return try {
            gson.fromJson(stateFile.readText(Charsets.UTF_8), AppStateData::class.java) ?: AppStateData()
        } catch (_: Exception) {
            AppStateData()
        }
    }

    @Synchronized
    private fun saveStateToDisk(state: AppStateData) {
        cachedState = state
        try {
            stateFile.writeText(gson.toJson(state), Charsets.UTF_8)
        } catch (_: Exception) {
        }
    }

    fun getDeviceId(): String = cachedState.deviceId

    fun getSavedFolderPath(): String? = cachedState.folderPath

    fun saveFolderPath(path: String) {
        saveStateToDisk(cachedState.copy(folderPath = path))
    }

    fun getSavedVolume(): Float = cachedState.volume.coerceIn(0f, 1f)

    fun saveVolume(vol: Float) {
        saveStateToDisk(cachedState.copy(volume = vol.coerceIn(0f, 1f)))
    }

    fun getFavorites(): Set<String> = cachedState.favorites.toSet()

    fun saveFavorites(favs: Set<String>) {
        saveStateToDisk(cachedState.copy(favorites = favs.toList()))
    }

    fun toggleFavorite(path: String): Set<String> {
        val updated = cachedState.favorites.toMutableSet()
        if (updated.contains(path)) updated.remove(path) else updated.add(path)
        saveFavorites(updated)
        return updated
    }

    fun getPlaylists(): List<UserPlaylist> = cachedState.playlists

    fun savePlaylists(playlists: List<UserPlaylist>) {
        saveStateToDisk(cachedState.copy(playlists = playlists))
    }

    suspend fun loadSongsFromFolder(folderPath: String): List<Song> = withContext(Dispatchers.IO) {
        val dir = File(folderPath)
        if (!dir.exists() || !dir.isDirectory) return@withContext emptyList()
        val files = dir.listFiles() ?: return@withContext emptyList()
        val songs = mutableListOf<Song>()

        for (file in files) {
            if (!file.isFile) continue
            val ext = file.extension.lowercase()
            if (ext !in audioExtensions) continue

            var title = file.nameWithoutExtension
            var artist = "Unknown Artist"
            var durationMs = 0L

            try {
                val audioFile = AudioFileIO.read(file)
                val header = audioFile.audioHeader
                if (header != null && header.trackLength > 0) {
                    durationMs = header.trackLength * 1000L
                }
                val tag = audioFile.tag
                if (tag != null) {
                    tag.getFirst(FieldKey.TITLE)?.takeIf { it.isNotBlank() }?.let { title = it }
                    tag.getFirst(FieldKey.ARTIST)?.takeIf { it.isNotBlank() }?.let { artist = it }
                }
            } catch (_: Exception) {
            }

            songs.add(
                Song(
                    path = file.absolutePath,
                    title = title,
                    artist = artist,
                    durationMs = durationMs,
                    lastModified = file.lastModified(),
                    fileName = file.name
                )
            )
        }
        songs.sortedBy { it.title.lowercase() }
    }

    private fun readBufferedArt(path: String): BufferedImage? {
        return try {
            val file = File(path)
            if (!file.exists()) return null
            val audioFile = AudioFileIO.read(file)
            val artwork = audioFile.tag?.firstArtwork ?: return null
            val bytes = artwork.binaryData ?: return null
            ImageIO.read(ByteArrayInputStream(bytes))
        } catch (_: Exception) {
            null
        }
    }

    suspend fun loadAlbumArt(path: String): ImageBitmap? = withContext(Dispatchers.IO) {
        artCache[path]?.let { return@withContext it }
        if (missingArtCache.containsKey(path)) return@withContext null
        val buffered = readBufferedArt(path)
        if (buffered != null) {
            val img = buffered.toComposeImageBitmap()
            artCache[path] = img
            img
        } else {
            missingArtCache[path] = true
            null
        }
    }

    suspend fun extractCoverAccentColors(path: String): Pair<Color, Color> = withContext(Dispatchers.IO) {
        colorPairCache[path]?.let { return@withContext it }
        val defaultPair = Pair(Color(0xFF144B27), Color(0xFF0A2E17))
        val img = readBufferedArt(path) ?: return@withContext defaultPair

        var sumR = 0L
        var sumG = 0L
        var sumB = 0L
        var vibrantR = 0
        var vibrantG = 0
        var vibrantB = 0
        var maxSaturation = -1f
        var count = 0

        val stepX = (img.width / 24).coerceAtLeast(1)
        val stepY = (img.height / 24).coerceAtLeast(1)

        for (x in 0 until img.width step stepX) {
            for (y in 0 until img.height step stepY) {
                val rgb = img.getRGB(x, y)
                val r = (rgb shr 16) and 0xFF
                val g = (rgb shr 8) and 0xFF
                val b = rgb and 0xFF
                sumR += r
                sumG += g
                sumB += b
                count++

                val maxC = maxOf(r, g, b)
                val minC = minOf(r, g, b)
                val sat = if (maxC == 0) 0f else (maxC - minC).toFloat() / maxC.toFloat()
                if (sat > maxSaturation && maxC in 45..245) {
                    maxSaturation = sat
                    vibrantR = r
                    vibrantG = g
                    vibrantB = b
                }
            }
        }

        if (count == 0) return@withContext defaultPair

        val avgR = (sumR / count).toInt()
        val avgG = (sumG / count).toInt()
        val avgB = (sumB / count).toInt()

        val pR = ((if (maxSaturation > 0.25f) vibrantR else avgR) * 0.72f).toInt().coerceIn(14, 220)
        val pG = ((if (maxSaturation > 0.25f) vibrantG else avgG) * 0.72f).toInt().coerceIn(14, 220)
        val pB = ((if (maxSaturation > 0.25f) vibrantB else avgB) * 0.72f).toInt().coerceIn(14, 220)

        val sR = (avgR * 0.48f).toInt().coerceIn(10, 180)
        val sG = (avgG * 0.48f).toInt().coerceIn(10, 180)
        val sB = (avgB * 0.48f).toInt().coerceIn(10, 180)

        val pair = Pair(Color(pR, pG, pB), Color(sR, sG, sB))
        colorPairCache[path] = pair
        pair
    }

    fun findMatchingSong(songs: List<Song>, title: String, artist: String, fileName: String): Song? {
        val cleanTitle = title.trim().lowercase()
        val cleanArtist = artist.trim().lowercase()
        val cleanFile = fileName.trim().lowercase()

        if (cleanTitle.isNotBlank() && cleanArtist.isNotBlank() && cleanArtist != "unknown artist") {
            songs.find {
                it.title.trim().equals(cleanTitle, ignoreCase = true) &&
                    it.artist.trim().equals(cleanArtist, ignoreCase = true)
            }?.let { return it }
        }
        if (cleanFile.isNotBlank()) {
            songs.find { it.fileName.trim().equals(cleanFile, ignoreCase = true) }?.let { return it }
        }
        if (cleanTitle.isNotBlank()) {
            songs.find { it.title.trim().equals(cleanTitle, ignoreCase = true) }?.let { return it }
        }
        return null
    }

    fun findSongByTrackKey(songs: List<Song>, key: String): Song? {
        val parts = key.split("|", limit = 2)
        val t = parts.getOrElse(0) { "" }
        val a = parts.getOrElse(1) { "" }
        return findMatchingSong(songs, t, a, "")
    }
}
EOF

cat << 'EOF' > src/main/kotlin/com/amoled/musicplayer/desktop/DesktopAudioPlayer.kt
package com.amoled.musicplayer.desktop

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import javafx.application.Platform
import javafx.scene.media.Media
import javafx.scene.media.MediaPlayer
import javafx.util.Duration
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class DesktopAudioPlayer {
    companion object {
        @Volatile
        private var fxInitialized = false

        fun ensureFxRuntime() {
            if (fxInitialized) return
            synchronized(this) {
                if (fxInitialized) return
                val latch = CountDownLatch(1)
                try {
                    Platform.startup { latch.countDown() }
                    latch.await(3, TimeUnit.SECONDS)
                } catch (_: IllegalStateException) {
                    // Already initialized
                }
                fxInitialized = true
            }
        }
    }

    private var mediaPlayer: MediaPlayer? = null

    val queue = mutableStateListOf<Song>()
    var currentIndex by mutableIntStateOf(-1)
        private set
    var isPlaying by mutableStateOf(false)
        private set
    var currentPositionMs by mutableLongStateOf(0L)
        private set
    var totalDurationMs by mutableLongStateOf(0L)
        private set
    var shuffleEnabled by mutableStateOf(false)
    var repeatMode by mutableIntStateOf(RepeatMode.ALL)
    var volume by mutableFloatStateOf(StorageHelper.getSavedVolume())
        private set
    var isMuted by mutableStateOf(false)
        private set

    var onTrackAutoCompleted: (() -> Boolean)? = null

    val currentSong: Song?
        get() = queue.getOrNull(currentIndex)

    init {
        ensureFxRuntime()
    }

    fun setQueueAndPlay(songs: List<Song>, startIndex: Int, startPositionMs: Long = 0L) {
        if (songs.isEmpty()) return
        queue.clear()
        queue.addAll(songs)
        val safeIdx = startIndex.coerceIn(0, queue.lastIndex)
        playAtIndex(safeIdx, startPositionMs)
    }

    fun playAtIndex(index: Int, startPositionMs: Long = 0L) {
        val song = queue.getOrNull(index) ?: return
        currentIndex = index
        currentPositionMs = startPositionMs
        totalDurationMs = song.durationMs

        val file = File(song.path)
        if (!file.exists()) {
            skipNext()
            return
        }

        Platform.runLater {
            try {
                mediaPlayer?.stop()
                mediaPlayer?.dispose()
            } catch (_: Exception) {
            }

            try {
                val media = Media(file.toURI().toString())
                val mp = MediaPlayer(media)
                mp.volume = if (isMuted) 0.0 else volume.toDouble()

                mp.setOnReady {
                    val dur = media.duration?.toMillis()?.toLong() ?: song.durationMs
                    if (dur > 0L) totalDurationMs = dur
                    if (startPositionMs > 0L) {
                        mp.seek(Duration.millis(startPositionMs.toDouble()))
                    }
                    mp.play()
                    isPlaying = true
                }

                mp.setOnPlaying { isPlaying = true }
                mp.setOnPaused { isPlaying = false }
                mp.setOnStopped { isPlaying = false }

                mp.setOnEndOfMedia {
                    val stopAfterSong = onTrackAutoCompleted?.invoke() ?: false
                    if (stopAfterSong) {
                        mp.pause()
                        isPlaying = false
                        return@setOnEndOfMedia
                    }
                    when (repeatMode) {
                        RepeatMode.ONE -> {
                            mp.seek(Duration.ZERO)
                            mp.play()
                        }
                        RepeatMode.ALL -> {
                            if (shuffleEnabled && queue.size > 1) {
                                val nextIdx = (queue.indices.filter { it != currentIndex }).random()
                                playAtIndex(nextIdx, 0L)
                            } else if (currentIndex + 1 < queue.size) {
                                playAtIndex(currentIndex + 1, 0L)
                            } else {
                                playAtIndex(0, 0L)
                            }
                        }
                        else -> {
                            if (shuffleEnabled && queue.size > 1) {
                                val nextIdx = (queue.indices.filter { it != currentIndex }).random()
                                playAtIndex(nextIdx, 0L)
                            } else if (currentIndex + 1 < queue.size) {
                                playAtIndex(currentIndex + 1, 0L)
                            } else {
                                isPlaying = false
                            }
                        }
                    }
                }

                mediaPlayer = mp
            } catch (_: Exception) {
                isPlaying = false
            }
        }
    }

    fun togglePlayPause() {
        val mp = mediaPlayer ?: run {
            if (queue.isNotEmpty() && currentIndex in queue.indices) {
                playAtIndex(currentIndex, currentPositionMs)
            }
            return
        }
        Platform.runLater {
            if (mp.status == MediaPlayer.Status.PLAYING) {
                mp.pause()
                isPlaying = false
            } else {
                mp.play()
                isPlaying = true
            }
        }
    }

    fun play() {
        val mp = mediaPlayer ?: return
        Platform.runLater {
            mp.play()
            isPlaying = true
        }
    }

    fun pause() {
        val mp = mediaPlayer ?: return
        Platform.runLater {
            mp.pause()
            isPlaying = false
        }
    }

    fun seekTo(positionMs: Long) {
        val clamped = positionMs.coerceIn(0L, totalDurationMs.coerceAtLeast(1L))
        currentPositionMs = clamped
        val mp = mediaPlayer ?: return
        Platform.runLater {
            mp.seek(Duration.millis(clamped.toDouble()))
        }
    }

    fun skipNext() {
        if (queue.isEmpty()) return
        if (shuffleEnabled && queue.size > 1) {
            val nextIdx = (queue.indices.filter { it != currentIndex }).random()
            playAtIndex(nextIdx, 0L)
        } else if (currentIndex + 1 < queue.size) {
            playAtIndex(currentIndex + 1, 0L)
        } else {
            playAtIndex(0, 0L)
        }
    }

    fun skipPrevious() {
        if (queue.isEmpty()) return
        if (currentPositionMs > 4000L) {
            seekTo(0L)
            return
        }
        if (currentIndex - 1 >= 0) {
            playAtIndex(currentIndex - 1, 0L)
        } else {
            playAtIndex(queue.lastIndex, 0L)
        }
    }

    fun playNextInQueue(song: Song) {
        if (queue.isEmpty()) {
            setQueueAndPlay(listOf(song), 0)
        } else {
            val insertAt = (currentIndex + 1).coerceAtMost(queue.size)
            queue.add(insertAt, song)
        }
    }

    fun addToEndOfQueue(song: Song) {
        if (queue.isEmpty()) {
            setQueueAndPlay(listOf(song), 0)
        } else {
            queue.add(song)
        }
    }

    fun moveQueueItem(from: Int, to: Int) {
        if (from !in queue.indices || to !in queue.indices || from == to) return
        val activeSong = currentSong
        val item = queue.removeAt(from)
        queue.add(to, item)
        if (activeSong != null) {
            currentIndex = queue.indexOf(activeSong).coerceAtLeast(0)
        }
    }

    fun removeQueueItem(index: Int) {
        if (index !in queue.indices || queue.size <= 1 || index == currentIndex) return
        val activeSong = currentSong
        queue.removeAt(index)
        if (activeSong != null) {
            currentIndex = queue.indexOf(activeSong).coerceAtLeast(0)
        }
    }

    fun setPlayerVolume(newVolume: Float) {
        val clamped = newVolume.coerceIn(0f, 1f)
        volume = clamped
        if (clamped > 0f) isMuted = false
        StorageHelper.saveVolume(clamped)
        Platform.runLater {
            mediaPlayer?.volume = if (isMuted) 0.0 else clamped.toDouble()
        }
    }

    fun toggleMute() {
        isMuted = !isMuted
        Platform.runLater {
            mediaPlayer?.volume = if (isMuted) 0.0 else volume.toDouble()
        }
    }

    fun pollPosition() {
        val mp = mediaPlayer ?: return
        if (mp.status == MediaPlayer.Status.PLAYING) {
            val pos = mp.currentTime?.toMillis()?.toLong() ?: return
            if (pos >= 0L) currentPositionMs = pos
            val dur = mp.totalDuration?.toMillis()?.toLong() ?: 0L
            if (dur > 0L) totalDurationMs = dur
        }
    }

    fun release() {
        Platform.runLater {
            try {
                mediaPlayer?.stop()
                mediaPlayer?.dispose()
            } catch (_: Exception) {
            }
        }
    }
}
EOF

cat << 'EOF' > src/main/kotlin/com/amoled/musicplayer/desktop/LanSyncManager.kt
package com.amoled.musicplayer.desktop

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.google.gson.Gson
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.BufferedReader
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.io.PrintWriter
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import javax.jmdns.JmDNS
import javax.jmdns.ServiceEvent
import javax.jmdns.ServiceInfo
import javax.jmdns.ServiceListener

class LanSyncManager(
    private val onRemoteCommand: (LanPacket) -> LanPacket
) {
    companion object {
        const val SERVICE_TYPE = "_amoledmusic._tcp.local."
    }

    private val gson = Gson()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    val localDeviceId: String = StorageHelper.getDeviceId()
    val localDeviceName: String = try {
        InetAddress.getLocalHost().hostName?.takeIf { it.isNotBlank() } ?: "Windows PC"
    } catch (_: Exception) {
        "Windows PC"
    }

    val discoveredDevices = mutableStateListOf<LanDevice>()
    var activeTargetDevice by mutableStateOf<LanDevice?>(null)
    var remotePlaybackState by mutableStateOf<RemotePlaybackState?>(null)

    private var serverSocket: ServerSocket? = null
    private var serverJob: Job? = null
    private var jmdns: JmDNS? = null
    private var isStarted = false

    fun start() {
        if (isStarted) return
        isStarted = true
        scope.launch {
            try {
                val socket = ServerSocket(0)
                serverSocket = socket
                val localPort = socket.localPort

                serverJob = launch {
                    while (isActive && !socket.isClosed) {
                        try {
                            val client = socket.accept()
                            launch { handleClient(client) }
                        } catch (_: Exception) {
                        }
                    }
                }

                val bindAddress = findLanIpv4Address() ?: InetAddress.getLocalHost()
                val dns = JmDNS.create(bindAddress, localDeviceName)
                jmdns = dns

                val props = mapOf(
                    "id" to localDeviceId,
                    "name" to localDeviceName,
                    "platform" to "windows"
                )
                val serviceInfo = ServiceInfo.create(
                    SERVICE_TYPE,
                    "AmoledMusic-$localDeviceId",
                    localPort,
                    0,
                    0,
                    props
                )
                dns.registerService(serviceInfo)

                dns.addServiceListener(SERVICE_TYPE, object : ServiceListener {
                    override fun serviceAdded(event: ServiceEvent) {
                        dns.requestServiceInfo(event.type, event.name, true)
                    }

                    override fun serviceRemoved(event: ServiceEvent) {
                        val lostName = event.name
                        scope.launch(Dispatchers.Main) {
                            discoveredDevices.removeAll { lostName.contains(it.deviceId) }
                            if (activeTargetDevice != null && lostName.contains(activeTargetDevice!!.deviceId)) {
                                activeTargetDevice = null
                                remotePlaybackState = null
                            }
                        }
                    }

                    override fun serviceResolved(event: ServiceEvent) {
                        val info = event.info ?: return
                        val id = info.getPropertyString("id")
                            ?: info.name.removePrefix("AmoledMusic-")
                        if (id == localDeviceId) return

                        val host = info.inet4Addresses.firstOrNull()?.hostAddress
                            ?: info.hostAddresses.firstOrNull()
                            ?: return
                        val name = info.getPropertyString("name") ?: "Android Phone"
                        val platform = info.getPropertyString("platform") ?: "android"

                        val peer = LanDevice(
                            deviceId = id,
                            deviceName = name,
                            platform = platform,
                            host = host,
                            port = info.port
                        )

                        scope.launch(Dispatchers.Main) {
                            val existingIdx = discoveredDevices.indexOfFirst { it.deviceId == id }
                            if (existingIdx >= 0) {
                                discoveredDevices[existingIdx] = peer
                            } else {
                                discoveredDevices.add(peer)
                            }
                        }
                    }
                })
            } catch (_: Exception) {
                isStarted = false
            }
        }
    }

    private fun findLanIpv4Address(): InetAddress? {
        return try {
            val interfaces = NetworkInterface.getNetworkInterfaces() ?: return null
            for (ni in interfaces) {
                if (!ni.isUp || ni.isLoopback || ni.isVirtual) continue
                for (addr in ni.inetAddresses) {
                    if (addr is Inet4Address && !addr.isLoopbackAddress && addr.isSiteLocalAddress) {
                        return addr
                    }
                }
            }
            null
        } catch (_: Exception) {
            null
        }
    }

    private fun handleClient(client: Socket) {
        try {
            client.soTimeout = 4000
            val reader = BufferedReader(InputStreamReader(client.getInputStream(), Charsets.UTF_8))
            val writer = PrintWriter(OutputStreamWriter(client.getOutputStream(), Charsets.UTF_8), true)
            val line = reader.readLine()
            if (!line.isNullOrBlank()) {
                val incoming = gson.fromJson(line, LanPacket::class.java)
                val response = onRemoteCommand(incoming)
                writer.println(gson.toJson(response))
            }
        } catch (_: Exception) {
        } finally {
            try {
                client.close()
            } catch (_: Exception) {
            }
        }
    }

    suspend fun sendPacket(device: LanDevice, packet: LanPacket): LanPacket? = withContext(Dispatchers.IO) {
        val enriched = packet.copy(
            senderId = localDeviceId,
            senderName = localDeviceName,
            senderPlatform = "windows"
        )
        var socket: Socket? = null
        try {
            socket = Socket()
            socket.connect(InetSocketAddress(device.host, device.port), 2500)
            socket.soTimeout = 3000
            val writer = PrintWriter(OutputStreamWriter(socket.getOutputStream(), Charsets.UTF_8), true)
            val reader = BufferedReader(InputStreamReader(socket.getInputStream(), Charsets.UTF_8))
            writer.println(gson.toJson(enriched))
            val replyLine = reader.readLine()
            if (!replyLine.isNullOrBlank()) {
                gson.fromJson(replyLine, LanPacket::class.java)
            } else null
        } catch (_: Exception) {
            null
        } finally {
            try {
                socket?.close()
            } catch (_: Exception) {
            }
        }
    }

    fun stop() {
        isStarted = false
        try {
            jmdns?.unregisterAllServices()
            jmdns?.close()
        } catch (_: Exception) {
        }
        try {
            serverJob?.cancel()
            serverSocket?.close()
        } catch (_: Exception) {
        }
    }
}
EOF

cat << 'EOF' > src/main/kotlin/com/amoled/musicplayer/desktop/Main.kt
package com.amoled.musicplayer.desktop

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.QueueMusic
import androidx.compose.material.icons.automirrored.filled.Sort
import androidx.compose.material.icons.automirrored.filled.VolumeOff
import androidx.compose.material.icons.automirrored.filled.VolumeUp
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.input.key.*
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Window
import androidx.compose.ui.window.WindowPosition
import androidx.compose.ui.window.application
import androidx.compose.ui.window.rememberWindowState
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.io.File
import java.util.UUID
import java.util.concurrent.TimeUnit
import javax.swing.JFileChooser
import javax.swing.UIManager

private val AmoledBlack = Color(0xFF000000)
private val SidebarDark = Color(0xFF090909)
private val SurfaceDark = Color(0xFF121212)
private val CardElevated = Color(0xFF1E1E1E)
private val SpotifyGreen = Color(0xFF1DB954)
private val TextPrimary = Color(0xFFFFFFFF)
private val TextSecondary = Color(0xFFB3B3B3)

enum class RightPanelMode {
    NONE, QUEUE, DEVICES
}

fun main() = application {
    try {
        UIManager.setLookAndFeel(UIManager.getSystemLookAndFeelClassName())
    } catch (_: Exception) {
    }

    val audioPlayer = remember { DesktopAudioPlayer() }
    val searchFocusRequester = remember { FocusRequester() }

    val windowState = rememberWindowState(
        size = DpSize(1220.dp, 800.dp),
        position = WindowPosition.Aligned(Alignment.Center)
    )

    Window(
        onCloseRequest = {
            audioPlayer.release()
            exitApplication()
        },
        state = windowState,
        title = "Music Player",
        onPreviewKeyEvent = { event ->
            if (event.type == KeyEventType.KeyDown) {
                when {
                    event.key == Key.Spacebar && !event.isCtrlPressed -> {
                        audioPlayer.togglePlayPause()
                        true
                    }
                    event.key == Key.DirectionRight && event.isCtrlPressed -> {
                        audioPlayer.skipNext()
                        true
                    }
                    event.key == Key.DirectionLeft && event.isCtrlPressed -> {
                        audioPlayer.skipPrevious()
                        true
                    }
                    event.key == Key.F && event.isCtrlPressed -> {
                        try {
                            searchFocusRequester.requestFocus()
                        } catch (_: Exception) {
                        }
                        true
                    }
                    event.key == Key.M && event.isCtrlPressed -> {
                        audioPlayer.toggleMute()
                        true
                    }
                    else -> false
                }
            } else false
        }
    ) {
        val darkColors = darkColorScheme(
            primary = SpotifyGreen,
            onPrimary = AmoledBlack,
            background = AmoledBlack,
            surface = SurfaceDark,
            surfaceVariant = CardElevated,
            onBackground = TextPrimary,
            onSurface = TextPrimary,
            onSurfaceVariant = TextSecondary
        )
        MaterialTheme(colorScheme = darkColors) {
            Surface(modifier = Modifier.fillMaxSize(), color = AmoledBlack) {
                DesktopMusicPlayerApp(
                    audioPlayer = audioPlayer,
                    searchFocusRequester = searchFocusRequester
                )
            }
        }
    }
}

@Composable
fun DesktopMusicPlayerApp(
    audioPlayer: DesktopAudioPlayer,
    searchFocusRequester: FocusRequester
) {
    val uiScope = rememberCoroutineScope()

    var folderPath by remember { mutableStateOf(StorageHelper.getSavedFolderPath()) }
    var allSongs by remember { mutableStateOf<List<Song>>(emptyList()) }
    var isLoadingSongs by remember { mutableStateOf(false) }

    var favorites by remember { mutableStateOf(StorageHelper.getFavorites()) }
    var playlists by remember { mutableStateOf(StorageHelper.getPlaylists()) }

    // Navigation: 0 = All Songs, 1 = Favorites, 2 = Specific Playlist
    var selectedSection by remember { mutableIntStateOf(0) }
    var selectedPlaylistId by remember { mutableStateOf<String?>(null) }

    var searchQuery by remember { mutableStateOf("") }
    var sortOption by remember { mutableStateOf(SortOption.TITLE_ASC) }
    var showSortMenu by remember { mutableStateOf(false) }

    var isStageExpanded by remember { mutableStateOf(false) }
    var rightPanelMode by remember { mutableStateOf(RightPanelMode.NONE) }

    var sleepRemainingSec by remember { mutableIntStateOf(0) }
    var sleepAfterSong by remember { mutableStateOf(false) }
    var showSleepDialog by remember { mutableStateOf(false) }

    var showCreatePlaylistDialog by remember { mutableStateOf(false) }
    var songForPlaylistDialog by remember { mutableStateOf<Song?>(null) }

    var toastMessage by remember { mutableStateOf<String?>(null) }
    var toastTriggerId by remember { mutableIntStateOf(0) }

    fun showToast(msg: String) {
        toastMessage = msg
        toastTriggerId += 1
    }

    LaunchedEffect(toastTriggerId) {
        if (toastTriggerId > 0) {
            delay(2000L)
            toastMessage = null
        }
    }

    audioPlayer.onTrackAutoCompleted = {
        if (sleepAfterSong) {
            sleepAfterSong = false
            showToast("Sleep timer paused playback")
            true
        } else {
            false
        }
    }

    fun pickMusicFolder() {
        val chooser = JFileChooser().apply {
            fileSelectionMode = JFileChooser.DIRECTORIES_ONLY
            dialogTitle = "Select Your Music Folder"
            folderPath?.let { File(it).takeIf { f -> f.exists() }?.let { dir -> currentDirectory = dir } }
        }
        if (chooser.showOpenDialog(null) == JFileChooser.APPROVE_OPTION) {
            val chosen = chooser.selectedFile.absolutePath
            StorageHelper.saveFolderPath(chosen)
            folderPath = chosen
        }
    }

    fun buildPortableLibraryPacket(type: String): LanPacket {
        val catalog = allSongs
        val favKeys = favorites.mapNotNull { path ->
            catalog.find { it.path == path }?.normalizedKey()
        }.distinct()

        val portablePlaylists = playlists.map { pl ->
            PortablePlaylist(
                id = pl.id,
                name = pl.name,
                trackKeys = pl.songPaths.mapNotNull { path ->
                    catalog.find { it.path == path }?.normalizedKey()
                }.distinct()
            )
        }

        val activeSong = audioPlayer.currentSong
        return LanPacket(
            type = type,
            title = activeSong?.title ?: "",
            artist = activeSong?.artist ?: "",
            fileName = activeSong?.fileName ?: "",
            isPlaying = audioPlayer.isPlaying,
            positionMs = audioPlayer.currentPositionMs,
            durationMs = audioPlayer.totalDurationMs,
            shuffleEnabled = audioPlayer.shuffleEnabled,
            repeatMode = audioPlayer.repeatMode,
            favoriteKeys = favKeys,
            playlists = portablePlaylists
        )
    }

    fun mergeIncomingLibrary(packet: LanPacket) {
        val catalog = allSongs
        if (catalog.isEmpty()) return

        if (packet.favoriteKeys.isNotEmpty()) {
            val updatedFavs = favorites.toMutableSet()
            var changed = false
            for (key in packet.favoriteKeys) {
                val match = StorageHelper.findSongByTrackKey(catalog, key)
                if (match != null && updatedFavs.add(match.path)) {
                    changed = true
                }
            }
            if (changed) {
                favorites = updatedFavs
                StorageHelper.saveFavorites(updatedFavs)
            }
        }

        if (packet.playlists.isNotEmpty()) {
            val currentPlaylists = playlists.toMutableList()
            var playlistChanged = false
            for (remotePl in packet.playlists) {
                val matchedPaths = remotePl.trackKeys.mapNotNull { key ->
                    StorageHelper.findSongByTrackKey(catalog, key)?.path
                }.distinct()
                if (matchedPaths.isEmpty()) continue

                val existingIdx = currentPlaylists.indexOfFirst {
                    it.id == remotePl.id || it.name.equals(remotePl.name, ignoreCase = true)
                }
                if (existingIdx >= 0) {
                    val existing = currentPlaylists[existingIdx]
                    val mergedPaths = (existing.songPaths + matchedPaths).distinct()
                    if (mergedPaths.size != existing.songPaths.size) {
                        currentPlaylists[existingIdx] = existing.copy(songPaths = mergedPaths)
                        playlistChanged = true
                    }
                } else {
                    currentPlaylists.add(
                        UserPlaylist(
                            id = remotePl.id.ifBlank { UUID.randomUUID().toString() },
                            name = remotePl.name,
                            songPaths = matchedPaths
                        )
                    )
                    playlistChanged = true
                }
            }
            if (playlistChanged) {
                playlists = currentPlaylists
                StorageHelper.savePlaylists(currentPlaylists)
            }
        }
    }

    val lanSyncManager = remember {
        LanSyncManager { incoming ->
            uiScope.launch {
                when (incoming.type) {
                    "CMD_PLAY_PAUSE" -> audioPlayer.togglePlayPause()
                    "CMD_PLAY" -> audioPlayer.play()
                    "CMD_PAUSE" -> audioPlayer.pause()
                    "CMD_NEXT" -> audioPlayer.skipNext()
                    "CMD_PREV" -> audioPlayer.skipPrevious()
                    "CMD_SEEK" -> audioPlayer.seekTo(incoming.positionMs.coerceAtLeast(0L))
                    "CMD_PLAY_TRACK" -> {
                        val match = StorageHelper.findMatchingSong(
                            allSongs,
                            incoming.title,
                            incoming.artist,
                            incoming.fileName
                        )
                        if (match != null) {
                            val idx = allSongs.indexOfFirst { it.path == match.path }.coerceAtLeast(0)
                            audioPlayer.setQueueAndPlay(allSongs, idx, incoming.positionMs)
                        }
                    }
                    "SYNC_LIBRARY" -> mergeIncomingLibrary(incoming)
                }
            }
            buildPortableLibraryPacket("STATE_REPLY")
        }
    }

    DisposableEffect(Unit) {
        lanSyncManager.start()
        onDispose { lanSyncManager.stop() }
    }

    // Load tracks when folder changes
    LaunchedEffect(folderPath) {
        val path = folderPath ?: return@LaunchedEffect
        isLoadingSongs = true
        allSongs = StorageHelper.loadSongsFromFolder(path)
        isLoadingSongs = false
    }

    // Local playback position + Sleep Timer ticker
    LaunchedEffect(sleepRemainingSec) {
        while (true) {
            audioPlayer.pollPosition()
            if (sleepRemainingSec > 0) {
                delay(1000L)
                sleepRemainingSec -= 1
                if (sleepRemainingSec == 0) {
                    audioPlayer.pause()
                    showToast("Sleep timer paused playback")
                }
            } else {
                delay(250L)
            }
        }
    }

    // Remote state polling + background library sync with Android Phone
    val activeRemoteDevice = lanSyncManager.activeTargetDevice
    val remotePlaybackState = lanSyncManager.remotePlaybackState

    LaunchedEffect(activeRemoteDevice, lanSyncManager.discoveredDevices.size, allSongs) {
        var tick = 0
        while (true) {
            val target = lanSyncManager.activeTargetDevice
            if (target != null) {
                val reply = lanSyncManager.sendPacket(target, LanPacket(type = "GET_STATE"))
                if (reply != null) {
                    lanSyncManager.remotePlaybackState = RemotePlaybackState(
                        title = reply.title,
                        artist = reply.artist,
                        fileName = reply.fileName,
                        isPlaying = reply.isPlaying,
                        positionMs = reply.positionMs,
                        durationMs = reply.durationMs,
                        shuffleEnabled = reply.shuffleEnabled,
                        repeatMode = reply.repeatMode
                    )
                    if (tick % 8 == 0) {
                        mergeIncomingLibrary(reply)
                    }
                }
            } else if (lanSyncManager.discoveredDevices.isNotEmpty() && tick % 10 == 0 && allSongs.isNotEmpty()) {
                val syncPacket = buildPortableLibraryPacket("SYNC_LIBRARY")
                for (peer in lanSyncManager.discoveredDevices.toList()) {
                    val reply = lanSyncManager.sendPacket(peer, syncPacket)
                    if (reply != null) mergeIncomingLibrary(reply)
                }
            }
            tick++
            delay(1000L)
        }
    }

    fun playSongList(songs: List<Song>, startIndex: Int) {
        val target = lanSyncManager.activeTargetDevice
        if (target != null) {
            val chosen = songs.getOrNull(startIndex) ?: return
            uiScope.launch {
                val reply = lanSyncManager.sendPacket(
                    target,
                    LanPacket(
                        type = "CMD_PLAY_TRACK",
                        title = chosen.title,
                        artist = chosen.artist,
                        fileName = chosen.fileName,
                        positionMs = 0L
                    )
                )
                if (reply != null) {
                    lanSyncManager.remotePlaybackState = RemotePlaybackState(
                        title = reply.title,
                        artist = reply.artist,
                        fileName = reply.fileName,
                        isPlaying = reply.isPlaying,
                        positionMs = reply.positionMs,
                        durationMs = reply.durationMs
                    )
                }
                showToast("Playing on ${target.deviceName}")
            }
        } else {
            audioPlayer.setQueueAndPlay(songs, startIndex, 0L)
        }
    }

    fun switchPlaybackDevice(newTarget: LanDevice?) {
        val previousTarget = lanSyncManager.activeTargetDevice
        if (previousTarget?.deviceId == newTarget?.deviceId) return

        uiScope.launch {
            if (newTarget != null) {
                val localSong = audioPlayer.currentSong
                val pos = audioPlayer.currentPositionMs
                audioPlayer.pause()
                lanSyncManager.activeTargetDevice = newTarget

                if (localSong != null) {
                    val reply = lanSyncManager.sendPacket(
                        newTarget,
                        LanPacket(
                            type = "CMD_PLAY_TRACK",
                            title = localSong.title,
                            artist = localSong.artist,
                            fileName = localSong.fileName,
                            positionMs = pos
                        )
                    )
                    if (reply != null) {
                        lanSyncManager.remotePlaybackState = RemotePlaybackState(
                            title = reply.title,
                            artist = reply.artist,
                            fileName = reply.fileName,
                            isPlaying = reply.isPlaying,
                            positionMs = reply.positionMs,
                            durationMs = reply.durationMs
                        )
                    }
                }
                showToast("Connected to ${newTarget.deviceName}")
            } else if (previousTarget != null) {
                val state = lanSyncManager.remotePlaybackState
                lanSyncManager.sendPacket(previousTarget, LanPacket(type = "CMD_PAUSE"))
                lanSyncManager.activeTargetDevice = null
                lanSyncManager.remotePlaybackState = null

                if (state != null && state.title.isNotBlank()) {
                    val match = StorageHelper.findMatchingSong(
                        allSongs,
                        state.title,
                        state.artist,
                        state.fileName
                    )
                    if (match != null) {
                        val idx = allSongs.indexOfFirst { it.path == match.path }.coerceAtLeast(0)
                        audioPlayer.setQueueAndPlay(allSongs, idx, state.positionMs)
                    }
                }
                showToast("Playing on This Windows PC")
            }
        }
    }

    val displaySong = remember(activeRemoteDevice, remotePlaybackState, audioPlayer.currentSong, allSongs) {
        if (activeRemoteDevice != null && remotePlaybackState != null && remotePlaybackState.title.isNotBlank()) {
            StorageHelper.findMatchingSong(
                allSongs,
                remotePlaybackState.title,
                remotePlaybackState.artist,
                remotePlaybackState.fileName
            ) ?: Song(
                path = "remote://${remotePlaybackState.title}",
                title = remotePlaybackState.title,
                artist = remotePlaybackState.artist.ifBlank { activeRemoteDevice.deviceName },
                durationMs = remotePlaybackState.durationMs,
                lastModified = 0L,
                fileName = remotePlaybackState.fileName
            )
        } else {
            audioPlayer.currentSong
        }
    }

    val displayIsPlaying = if (activeRemoteDevice != null) {
        remotePlaybackState?.isPlaying ?: false
    } else {
        audioPlayer.isPlaying
    }

    val displayPosition = if (activeRemoteDevice != null) {
        remotePlaybackState?.positionMs ?: 0L
    } else {
        audioPlayer.currentPositionMs
    }

    val displayDuration = if (activeRemoteDevice != null) {
        remotePlaybackState?.durationMs ?: 0L
    } else {
        audioPlayer.totalDurationMs
    }

    Box(modifier = Modifier.fillMaxSize().background(AmoledBlack)) {
        if (folderPath == null) {
            // First-launch single-folder picker
            Column(
                modifier = Modifier.fillMaxSize().padding(48.dp),
                verticalArrangement = Arrangement.Center,
                horizontalAlignment = Alignment.CenterHorizontally
            ) {
                Box(
                    modifier = Modifier
                        .size(96.dp)
                        .clip(CircleShape)
                        .background(CardElevated),
                    contentAlignment = Alignment.Center
                ) {
                    Icon(
                        imageVector = Icons.Default.FolderOpen,
                        contentDescription = null,
                        tint = SpotifyGreen,
                        modifier = Modifier.size(48.dp)
                    )
                }
                Spacer(modifier = Modifier.height(24.dp))
                Text("Your Music, One Folder", color = TextPrimary, fontSize = 28.sp, fontWeight = FontWeight.Bold)
                Spacer(modifier = Modifier.height(10.dp))
                Text(
                    text = "Choose the exact folder where your music lives on Windows. Works 100% offline and links automatically with your phone on home Wi-Fi.",
                    color = TextSecondary,
                    fontSize = 15.sp
                )
                Spacer(modifier = Modifier.height(32.dp))
                Button(
                    onClick = { pickMusicFolder() },
                    colors = ButtonDefaults.buttonColors(containerColor = SpotifyGreen, contentColor = AmoledBlack),
                    shape = RoundedCornerShape(50),
                    modifier = Modifier.height(50.dp).width(260.dp)
                ) {
                    Icon(Icons.Default.CreateNewFolder, contentDescription = null)
                    Spacer(modifier = Modifier.width(8.dp))
                    Text("Select Music Folder", fontWeight = FontWeight.Bold, fontSize = 16.sp)
                }
            }
        } else {
            Column(modifier = Modifier.fillMaxSize()) {
                // Top Workspace: Left Sidebar + Center Main Area + Optional Right Panel
                Row(modifier = Modifier.weight(1f).fillMaxWidth()) {
                    // 1. Left Navigation Sidebar
                    Column(
                        modifier = Modifier
                            .width(240.dp)
                            .fillMaxHeight()
                            .background(SidebarDark)
                            .padding(16.dp)
                    ) {
                        // Folder Card
                        Surface(
                            color = CardElevated,
                            shape = RoundedCornerShape(10.dp),
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable { pickMusicFolder() }
                        ) {
                            Row(
                                modifier = Modifier.padding(12.dp),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Icon(Icons.Default.FolderOpen, contentDescription = null, tint = SpotifyGreen, modifier = Modifier.size(22.dp))
                                Spacer(modifier = Modifier.width(10.dp))
                                Column(modifier = Modifier.weight(1f)) {
                                    Text(
                                        text = File(folderPath!!).name.ifBlank { folderPath!! },
                                        color = TextPrimary,
                                        fontWeight = FontWeight.Bold,
                                        fontSize = 13.sp,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis
                                    )
                                    Text("Change folder", color = TextSecondary, fontSize = 11.sp)
                                }
                            }
                        }

                        Spacer(modifier = Modifier.height(20.dp))

                        SidebarNavItem(
                            icon = Icons.Default.MusicNote,
                            label = "All Songs (${allSongs.size})",
                            selected = selectedSection == 0,
                            onClick = {
                                selectedSection = 0
                                selectedPlaylistId = null
                                isStageExpanded = false
                            }
                        )
                        Spacer(modifier = Modifier.height(6.dp))
                        SidebarNavItem(
                            icon = Icons.Default.Favorite,
                            label = "Favorites (${favorites.size})",
                            selected = selectedSection == 1,
                            onClick = {
                                selectedSection = 1
                                selectedPlaylistId = null
                                isStageExpanded = false
                            }
                        )

                        Spacer(modifier = Modifier.height(20.dp))
                        HorizontalDivider(color = CardElevated)
                        Spacer(modifier = Modifier.height(14.dp))

                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.SpaceBetween
                        ) {
                            Text("PLAYLISTS", color = TextSecondary, fontSize = 11.sp, fontWeight = FontWeight.Bold, letterSpacing = 1.2.sp)
                            IconButton(
                                onClick = { showCreatePlaylistDialog = true },
                                modifier = Modifier.size(28.dp)
                            ) {
                                Icon(Icons.Default.Add, contentDescription = "New Playlist", tint = SpotifyGreen, modifier = Modifier.size(18.dp))
                            }
                        }

                        Spacer(modifier = Modifier.height(8.dp))

                        LazyColumn(modifier = Modifier.weight(1f)) {
                            items(playlists, key = { it.id }) { pl ->
                                val isSelected = selectedSection == 2 && selectedPlaylistId == pl.id
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(RoundedCornerShape(8.dp))
                                        .background(if (isSelected) CardElevated else Color.Transparent)
                                        .clickable {
                                            selectedSection = 2
                                            selectedPlaylistId = pl.id
                                            isStageExpanded = false
                                        }
                                        .padding(horizontal = 10.dp, vertical = 8.dp),
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    Icon(
                                        Icons.AutoMirrored.Filled.QueueMusic,
                                        contentDescription = null,
                                        tint = if (isSelected) SpotifyGreen else TextSecondary,
                                        modifier = Modifier.size(18.dp)
                                    )
                                    Spacer(modifier = Modifier.width(10.dp))
                                    Text(
                                        text = pl.name,
                                        color = if (isSelected) SpotifyGreen else TextPrimary,
                                        fontSize = 13.sp,
                                        fontWeight = if (isSelected) FontWeight.Bold else FontWeight.Normal,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.weight(1f)
                                    )
                                }
                            }
                        }

                        // Wi-Fi Link Status Pill
                        Surface(
                            color = CardElevated,
                            shape = RoundedCornerShape(10.dp),
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable {
                                    rightPanelMode = if (rightPanelMode == RightPanelMode.DEVICES) RightPanelMode.NONE else RightPanelMode.DEVICES
                                }
                        ) {
                            Row(
                                modifier = Modifier.padding(10.dp),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                val connectedCount = lanSyncManager.discoveredDevices.size
                                Icon(
                                    imageVector = Icons.Default.Devices,
                                    contentDescription = null,
                                    tint = if (connectedCount > 0 || activeRemoteDevice != null) SpotifyGreen else TextSecondary,
                                    modifier = Modifier.size(18.dp)
                                )
                                Spacer(modifier = Modifier.width(8.dp))
                                Column {
                                    Text(
                                        text = when {
                                            activeRemoteDevice != null -> "Controlling ${activeRemoteDevice.deviceName}"
                                            connectedCount > 0 -> "${lanSyncManager.discoveredDevices.first().deviceName} Ready"
                                            else -> "Offline Mode"
                                        },
                                        color = if (connectedCount > 0 || activeRemoteDevice != null) SpotifyGreen else TextPrimary,
                                        fontSize = 12.sp,
                                        fontWeight = FontWeight.SemiBold,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis
                                    )
                                    Text(
                                        text = if (connectedCount > 0) "Wi-Fi Link Active" else "Searching on Wi-Fi...",
                                        color = TextSecondary,
                                        fontSize = 10.sp
                                    )
                                }
                            }
                        }
                    }

                    // 2. Center Main View (Expanded Live Cover Stage OR Tracklist)
                    Box(modifier = Modifier.weight(1f).fillMaxHeight().background(AmoledBlack)) {
                        if (isStageExpanded && displaySong != null) {
                            ExpandedCoverStage(
                                song = displaySong,
                                isPlaying = displayIsPlaying,
                                activeDeviceName = activeRemoteDevice?.deviceName,
                                onCollapse = { isStageExpanded = false }
                            )
                        } else {
                            val activePlaylist = playlists.find { it.id == selectedPlaylistId }
                            val baseSongs = when (selectedSection) {
                                1 -> allSongs.filter { favorites.contains(it.path) }
                                2 -> activePlaylist?.songPaths?.mapNotNull { p -> allSongs.find { it.path == p } } ?: emptyList()
                                else -> allSongs
                            }

                            val displayedSongs = remember(baseSongs, searchQuery, sortOption) {
                                val filtered = if (searchQuery.isBlank()) baseSongs else {
                                    baseSongs.filter {
                                        it.title.contains(searchQuery, ignoreCase = true) ||
                                            it.artist.contains(searchQuery, ignoreCase = true)
                                    }
                                }
                                when (sortOption) {
                                    SortOption.TITLE_ASC -> filtered.sortedBy { it.title.lowercase() }
                                    SortOption.TITLE_DESC -> filtered.sortedByDescending { it.title.lowercase() }
                                    SortOption.DURATION_DESC -> filtered.sortedByDescending { it.durationMs }
                                    SortOption.RECENT -> filtered.sortedByDescending { it.lastModified }
                                }
                            }

                            Column(modifier = Modifier.fillMaxSize().padding(horizontal = 24.dp, vertical = 16.dp)) {
                                // Top Header & Search Bar
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(12.dp)
                                ) {
                                    Text(
                                        text = when (selectedSection) {
                                            1 -> "Favorites"
                                            2 -> activePlaylist?.name ?: "Playlist"
                                            else -> "All Songs"
                                        },
                                        color = TextPrimary,
                                        fontSize = 24.sp,
                                        fontWeight = FontWeight.Bold
                                    )

                                    if (selectedSection == 2 && activePlaylist != null) {
                                        IconButton(onClick = {
                                            val updated = playlists.filterNot { it.id == activePlaylist.id }
                                            playlists = updated
                                            StorageHelper.savePlaylists(updated)
                                            selectedSection = 0
                                            selectedPlaylistId = null
                                            showToast("Playlist deleted")
                                        }) {
                                            Icon(Icons.Default.Delete, contentDescription = "Delete Playlist", tint = TextSecondary)
                                        }
                                    }

                                    Spacer(modifier = Modifier.weight(1f))

                                    OutlinedTextField(
                                        value = searchQuery,
                                        onValueChange = { searchQuery = it },
                                        placeholder = { Text("Search songs (Ctrl+F)...", color = TextSecondary, fontSize = 13.sp) },
                                        singleLine = true,
                                        leadingIcon = { Icon(Icons.Default.Search, contentDescription = null, tint = TextSecondary) },
                                        trailingIcon = {
                                            if (searchQuery.isNotEmpty()) {
                                                IconButton(onClick = { searchQuery = "" }) {
                                                    Icon(Icons.Default.Close, contentDescription = "Clear", tint = TextSecondary)
                                                }
                                            }
                                        },
                                        modifier = Modifier.width(270.dp).focusRequester(searchFocusRequester),
                                        colors = OutlinedTextFieldDefaults.colors(
                                            focusedBorderColor = SpotifyGreen,
                                            unfocusedBorderColor = CardElevated,
                                            focusedTextColor = TextPrimary,
                                            unfocusedTextColor = TextPrimary
                                        )
                                    )

                                    Box {
                                        OutlinedButton(
                                            onClick = { showSortMenu = true },
                                            shape = RoundedCornerShape(50),
                                            colors = ButtonDefaults.outlinedButtonColors(contentColor = TextPrimary)
                                        ) {
                                            Icon(Icons.AutoMirrored.Filled.Sort, contentDescription = null, modifier = Modifier.size(18.dp))
                                            Spacer(modifier = Modifier.width(6.dp))
                                            Text(sortOption.label, fontSize = 12.sp)
                                        }
                                        DropdownMenu(
                                            expanded = showSortMenu,
                                            onDismissRequest = { showSortMenu = false },
                                            modifier = Modifier.background(CardElevated)
                                        ) {
                                            SortOption.entries.forEach { option ->
                                                DropdownMenuItem(
                                                    text = {
                                                        Text(
                                                            option.label,
                                                            color = if (sortOption == option) SpotifyGreen else TextPrimary
                                                        )
                                                    },
                                                    onClick = {
                                                        sortOption = option
                                                        showSortMenu = false
                                                    }
                                                )
                                            }
                                        }
                                    }

                                    Button(
                                        onClick = {
                                            if (displayedSongs.isNotEmpty()) {
                                                audioPlayer.shuffleEnabled = true
                                                playSongList(displayedSongs.shuffled(), 0)
                                                showToast("Shuffle Play: On")
                                            }
                                        },
                                        colors = ButtonDefaults.buttonColors(containerColor = SpotifyGreen, contentColor = AmoledBlack),
                                        shape = RoundedCornerShape(50)
                                    ) {
                                        Icon(Icons.Default.Shuffle, contentDescription = null, modifier = Modifier.size(18.dp))
                                        Spacer(modifier = Modifier.width(6.dp))
                                        Text("Shuffle Play", fontWeight = FontWeight.Bold)
                                    }
                                }

                                Spacer(modifier = Modifier.height(16.dp))

                                if (isLoadingSongs) {
                                    Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                                        CircularProgressIndicator(color = SpotifyGreen)
                                    }
                                } else if (displayedSongs.isEmpty()) {
                                    Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                                        Text("No songs found in this view.", color = TextSecondary)
                                    }
                                } else {
                                    LazyColumn(
                                        modifier = Modifier.fillMaxSize(),
                                        contentPadding = PaddingValues(bottom = 16.dp)
                                    ) {
                                        itemsIndexed(displayedSongs, key = { _, s -> s.path }) { idx, song ->
                                            val isCurrent = song.path == displaySong?.path
                                            var menuOpen by remember { mutableStateOf(false) }

                                            Row(
                                                modifier = Modifier
                                                    .fillMaxWidth()
                                                    .clip(RoundedCornerShape(8.dp))
                                                    .background(if (isCurrent) CardElevated else Color.Transparent)
                                                    .clickable { playSongList(displayedSongs, idx) }
                                                    .padding(horizontal = 12.dp, vertical = 8.dp),
                                                verticalAlignment = Alignment.CenterVertically
                                            ) {
                                                DesktopAlbumArt(path = song.path, sizeDp = 44)
                                                Spacer(modifier = Modifier.width(14.dp))
                                                Column(modifier = Modifier.weight(1f)) {
                                                    Text(
                                                        text = song.title,
                                                        color = if (isCurrent) SpotifyGreen else TextPrimary,
                                                        fontWeight = if (isCurrent) FontWeight.Bold else FontWeight.Medium,
                                                        fontSize = 14.sp,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.Ellipsis
                                                    )
                                                    Text(
                                                        text = song.artist,
                                                        color = TextSecondary,
                                                        fontSize = 12.sp,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.Ellipsis
                                                    )
                                                }
                                                Text(
                                                    text = formatDuration(song.durationMs),
                                                    color = TextSecondary,
                                                    fontSize = 12.sp,
                                                    modifier = Modifier.padding(horizontal = 16.dp)
                                                )
                                                IconButton(onClick = {
                                                    val wasFav = favorites.contains(song.path)
                                                    favorites = StorageHelper.toggleFavorite(song.path)
                                                    showToast(if (wasFav) "Removed from Favorites" else "Added to Favorites")
                                                }) {
                                                    val isFav = favorites.contains(song.path)
                                                    Icon(
                                                        imageVector = if (isFav) Icons.Default.Favorite else Icons.Default.FavoriteBorder,
                                                        contentDescription = "Favorite",
                                                        tint = if (isFav) SpotifyGreen else TextSecondary,
                                                        modifier = Modifier.size(20.dp)
                                                    )
                                                }
                                                Box {
                                                    IconButton(onClick = { menuOpen = true }) {
                                                        Icon(Icons.Default.MoreVert, contentDescription = "Options", tint = TextSecondary)
                                                    }
                                                    DropdownMenu(
                                                        expanded = menuOpen,
                                                        onDismissRequest = { menuOpen = false },
                                                        modifier = Modifier.background(CardElevated)
                                                    ) {
                                                        DropdownMenuItem(
                                                            leadingIcon = { Icon(Icons.Default.QueuePlayNext, contentDescription = null, tint = SpotifyGreen) },
                                                            text = { Text("Play Next", color = TextPrimary) },
                                                            onClick = {
                                                                menuOpen = false
                                                                audioPlayer.playNextInQueue(song)
                                                                showToast("Playing Next: ${song.title}")
                                                            }
                                                        )
                                                        DropdownMenuItem(
                                                            leadingIcon = { Icon(Icons.Default.AddToQueue, contentDescription = null, tint = TextPrimary) },
                                                            text = { Text("Add to Queue", color = TextPrimary) },
                                                            onClick = {
                                                                menuOpen = false
                                                                audioPlayer.addToEndOfQueue(song)
                                                                showToast("Added to Queue: ${song.title}")
                                                            }
                                                        )
                                                        DropdownMenuItem(
                                                            leadingIcon = { Icon(Icons.Default.PlaylistAdd, contentDescription = null, tint = TextPrimary) },
                                                            text = { Text("Add to Playlist", color = TextPrimary) },
                                                            onClick = {
                                                                menuOpen = false
                                                                songForPlaylistDialog = song
                                                            }
                                                        )
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // 3. Right Collapsible Panel (Queue OR Connect to a Device)
                    if (rightPanelMode != RightPanelMode.NONE) {
                        Column(
                            modifier = Modifier
                                .width(310.dp)
                                .fillMaxHeight()
                                .background(SidebarDark)
                                .padding(16.dp)
                        ) {
                            when (rightPanelMode) {
                                RightPanelMode.QUEUE -> {
                                    Row(
                                        modifier = Modifier.fillMaxWidth(),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.SpaceBetween
                                    ) {
                                        Text("Playing Queue (${audioPlayer.queue.size})", color = TextPrimary, fontWeight = FontWeight.Bold, fontSize = 16.sp)
                                        IconButton(onClick = { rightPanelMode = RightPanelMode.NONE }) {
                                            Icon(Icons.Default.Close, contentDescription = "Close", tint = TextSecondary)
                                        }
                                    }
                                    Spacer(modifier = Modifier.height(10.dp))
                                    LazyColumn(modifier = Modifier.fillMaxSize()) {
                                        itemsIndexed(audioPlayer.queue) { idx, song ->
                                            val isCurrent = idx == audioPlayer.currentIndex
                                            Row(
                                                modifier = Modifier
                                                    .fillMaxWidth()
                                                    .clip(RoundedCornerShape(8.dp))
                                                    .background(if (isCurrent) CardElevated else Color.Transparent)
                                                    .clickable { audioPlayer.playAtIndex(idx, 0L) }
                                                    .padding(8.dp),
                                                verticalAlignment = Alignment.CenterVertically
                                            ) {
                                                DesktopAlbumArt(path = song.path, sizeDp = 38)
                                                Spacer(modifier = Modifier.width(8.dp))
                                                Column(modifier = Modifier.weight(1f)) {
                                                    Text(
                                                        text = song.title,
                                                        color = if (isCurrent) SpotifyGreen else TextPrimary,
                                                        fontWeight = if (isCurrent) FontWeight.Bold else FontWeight.Normal,
                                                        fontSize = 13.sp,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.Ellipsis
                                                    )
                                                    Text(
                                                        text = song.artist,
                                                        color = TextSecondary,
                                                        fontSize = 11.sp,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.Ellipsis
                                                    )
                                                }
                                                if (idx > 0) {
                                                    IconButton(onClick = { audioPlayer.moveQueueItem(idx, idx - 1) }, modifier = Modifier.size(26.dp)) {
                                                        Icon(Icons.Default.KeyboardArrowUp, contentDescription = "Up", tint = TextSecondary)
                                                    }
                                                }
                                                if (idx < audioPlayer.queue.lastIndex) {
                                                    IconButton(onClick = { audioPlayer.moveQueueItem(idx, idx + 1) }, modifier = Modifier.size(26.dp)) {
                                                        Icon(Icons.Default.KeyboardArrowDown, contentDescription = "Down", tint = TextSecondary)
                                                    }
                                                }
                                                if (audioPlayer.queue.size > 1 && !isCurrent) {
                                                    IconButton(onClick = { audioPlayer.removeQueueItem(idx) }, modifier = Modifier.size(26.dp)) {
                                                        Icon(Icons.Default.Close, contentDescription = "Remove", tint = TextSecondary, modifier = Modifier.size(16.dp))
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }

                                RightPanelMode.DEVICES -> {
                                    Row(
                                        modifier = Modifier.fillMaxWidth(),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.SpaceBetween
                                    ) {
                                        Text("Connect to a Device", color = TextPrimary, fontWeight = FontWeight.Bold, fontSize = 16.sp)
                                        IconButton(onClick = { rightPanelMode = RightPanelMode.NONE }) {
                                            Icon(Icons.Default.Close, contentDescription = "Close", tint = TextSecondary)
                                        }
                                    }
                                    Text("Switch playback or sync playlists over Wi-Fi", color = TextSecondary, fontSize = 12.sp)
                                    Spacer(modifier = Modifier.height(14.dp))

                                    val isLocalActive = activeRemoteDevice == null
                                    Surface(
                                        color = if (isLocalActive) CardElevated else Color.Transparent,
                                        shape = RoundedCornerShape(10.dp),
                                        modifier = Modifier.fillMaxWidth().clickable { switchPlaybackDevice(null) }
                                    ) {
                                        Row(modifier = Modifier.padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
                                            Icon(Icons.Default.Computer, contentDescription = null, tint = if (isLocalActive) SpotifyGreen else TextPrimary)
                                            Spacer(modifier = Modifier.width(10.dp))
                                            Column(modifier = Modifier.weight(1f)) {
                                                Text("This Windows PC", color = if (isLocalActive) SpotifyGreen else TextPrimary, fontWeight = FontWeight.Bold, fontSize = 14.sp)
                                                Text(if (isLocalActive) "Active playback" else "Tap to switch here", color = TextSecondary, fontSize = 11.sp)
                                            }
                                            if (isLocalActive) Icon(Icons.AutoMirrored.Filled.VolumeUp, contentDescription = null, tint = SpotifyGreen)
                                        }
                                    }

                                    Spacer(modifier = Modifier.height(8.dp))

                                    if (lanSyncManager.discoveredDevices.isEmpty()) {
                                        Text(
                                            text = "Open Music Player on your Android phone on the same Wi-Fi to connect automatically.",
                                            color = TextSecondary,
                                            fontSize = 12.sp,
                                            modifier = Modifier.padding(vertical = 16.dp)
                                        )
                                    } else {
                                        lanSyncManager.discoveredDevices.forEach { peer ->
                                            val isSelected = activeRemoteDevice?.deviceId == peer.deviceId
                                            Surface(
                                                color = if (isSelected) CardElevated else Color.Transparent,
                                                shape = RoundedCornerShape(10.dp),
                                                modifier = Modifier
                                                    .fillMaxWidth()
                                                    .padding(vertical = 4.dp)
                                                    .clickable { switchPlaybackDevice(peer) }
                                            ) {
                                                Row(modifier = Modifier.padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
                                                    Icon(Icons.Default.Smartphone, contentDescription = null, tint = if (isSelected) SpotifyGreen else TextPrimary)
                                                    Spacer(modifier = Modifier.width(10.dp))
                                                    Column(modifier = Modifier.weight(1f)) {
                                                        Text(peer.deviceName, color = if (isSelected) SpotifyGreen else TextPrimary, fontWeight = FontWeight.Bold, fontSize = 14.sp)
                                                        Text(if (isSelected) "Playing on Phone" else "Tap to hand off playback", color = TextSecondary, fontSize = 11.sp)
                                                    }
                                                    if (isSelected) Icon(Icons.AutoMirrored.Filled.VolumeUp, contentDescription = null, tint = SpotifyGreen)
                                                }
                                            }
                                        }

                                        Spacer(modifier = Modifier.height(14.dp))
                                        OutlinedButton(
                                            onClick = {
                                                uiScope.launch {
                                                    val packet = buildPortableLibraryPacket("SYNC_LIBRARY")
                                                    for (peer in lanSyncManager.discoveredDevices.toList()) {
                                                        val reply = lanSyncManager.sendPacket(peer, packet)
                                                        if (reply != null) mergeIncomingLibrary(reply)
                                                    }
                                                    showToast("Playlists & Favorites synced")
                                                }
                                            },
                                            shape = RoundedCornerShape(50),
                                            modifier = Modifier.fillMaxWidth()
                                        ) {
                                            Icon(Icons.Default.Sync, contentDescription = null, tint = SpotifyGreen, modifier = Modifier.size(18.dp))
                                            Spacer(modifier = Modifier.width(6.dp))
                                            Text("Sync Playlists & Favorites Now", color = SpotifyGreen, fontSize = 12.sp)
                                        }
                                    }
                                }

                                else -> {}
                            }
                        }
                    }
                }

                // 4. Persistent Bottom Player Bar
                Surface(
                    color = SidebarDark,
                    modifier = Modifier.fillMaxWidth().height(92.dp)
                ) {
                    Row(
                        modifier = Modifier.fillMaxSize().padding(horizontal = 20.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        // Left: Song Info + Expand Cover Art
                        Row(
                            modifier = Modifier.weight(0.28f),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            if (displaySong != null) {
                                Box(
                                    modifier = Modifier.clickable { isStageExpanded = !isStageExpanded }
                                ) {
                                    DesktopAlbumArt(path = displaySong.path, sizeDp = 56)
                                }
                                Spacer(modifier = Modifier.width(12.dp))
                                Column(modifier = Modifier.weight(1f)) {
                                    Text(
                                        text = displaySong.title,
                                        color = TextPrimary,
                                        fontWeight = FontWeight.Bold,
                                        fontSize = 14.sp,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.clickable { isStageExpanded = !isStageExpanded }
                                    )
                                    Text(
                                        text = if (activeRemoteDevice != null) "${activeRemoteDevice.deviceName} • ${displaySong.artist}" else displaySong.artist,
                                        color = if (activeRemoteDevice != null) SpotifyGreen else TextSecondary,
                                        fontSize = 12.sp,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis
                                    )
                                }
                                if (!displaySong.path.startsWith("remote://")) {
                                    IconButton(onClick = {
                                        val wasFav = favorites.contains(displaySong.path)
                                        favorites = StorageHelper.toggleFavorite(displaySong.path)
                                        showToast(if (wasFav) "Removed from Favorites" else "Added to Favorites")
                                    }) {
                                        val isFav = favorites.contains(displaySong.path)
                                        Icon(
                                            imageVector = if (isFav) Icons.Default.Favorite else Icons.Default.FavoriteBorder,
                                            contentDescription = "Favorite",
                                            tint = if (isFav) SpotifyGreen else TextSecondary
                                        )
                                    }
                                }
                            } else {
                                Text("Select a song to play", color = TextSecondary, fontSize = 13.sp)
                            }
                        }

                        // Center: Transport Controls + Thin Spotify Seek Bar
                        Column(
                            modifier = Modifier.weight(0.44f),
                            horizontalAlignment = Alignment.CenterHorizontally
                        ) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(12.dp)
                            ) {
                                IconButton(onClick = {
                                    audioPlayer.shuffleEnabled = !audioPlayer.shuffleEnabled
                                    showToast(if (audioPlayer.shuffleEnabled) "Shuffle: On" else "Shuffle: Off")
                                }, modifier = Modifier.size(34.dp)) {
                                    Icon(
                                        Icons.Default.Shuffle,
                                        contentDescription = "Shuffle",
                                        tint = if (audioPlayer.shuffleEnabled) SpotifyGreen else TextSecondary,
                                        modifier = Modifier.size(20.dp)
                                    )
                                }
                                IconButton(onClick = {
                                    val target = lanSyncManager.activeTargetDevice
                                    if (target != null) {
                                        uiScope.launch { lanSyncManager.sendPacket(target, LanPacket(type = "CMD_PREV")) }
                                    } else audioPlayer.skipPrevious()
                                }, modifier = Modifier.size(36.dp)) {
                                    Icon(Icons.Default.SkipPrevious, contentDescription = "Previous", tint = TextPrimary, modifier = Modifier.size(26.dp))
                                }
                                IconButton(
                                    onClick = {
                                        val target = lanSyncManager.activeTargetDevice
                                        if (target != null) {
                                            uiScope.launch { lanSyncManager.sendPacket(target, LanPacket(type = "CMD_PLAY_PAUSE")) }
                                        } else audioPlayer.togglePlayPause()
                                    },
                                    modifier = Modifier
                                        .size(40.dp)
                                        .clip(CircleShape)
                                        .background(TextPrimary)
                                ) {
                                    Icon(
                                        imageVector = if (displayIsPlaying) Icons.Default.Pause else Icons.Default.PlayArrow,
                                        contentDescription = "Play Pause",
                                        tint = AmoledBlack,
                                        modifier = Modifier.size(24.dp)
                                    )
                                }
                                IconButton(onClick = {
                                    val target = lanSyncManager.activeTargetDevice
                                    if (target != null) {
                                        uiScope.launch { lanSyncManager.sendPacket(target, LanPacket(type = "CMD_NEXT")) }
                                    } else audioPlayer.skipNext()
                                }, modifier = Modifier.size(36.dp)) {
                                    Icon(Icons.Default.SkipNext, contentDescription = "Next", tint = TextPrimary, modifier = Modifier.size(26.dp))
                                }
                                IconButton(onClick = {
                                    val nextMode = when (audioPlayer.repeatMode) {
                                        RepeatMode.OFF -> RepeatMode.ALL
                                        RepeatMode.ALL -> RepeatMode.ONE
                                        else -> RepeatMode.OFF
                                    }
                                    audioPlayer.repeatMode = nextMode
                                    val msg = when (nextMode) {
                                        RepeatMode.ONE -> "Repeat: Current Song"
                                        RepeatMode.ALL -> "Repeat: All Songs"
                                        else -> "Repeat: Off"
                                    }
                                    showToast(msg)
                                }, modifier = Modifier.size(34.dp)) {
                                    val icon = if (audioPlayer.repeatMode == RepeatMode.ONE) Icons.Default.RepeatOne else Icons.Default.Repeat
                                    val tint = if (audioPlayer.repeatMode == RepeatMode.OFF) TextSecondary else SpotifyGreen
                                    Icon(icon, contentDescription = "Repeat", tint = tint, modifier = Modifier.size(20.dp))
                                }
                            }

                            Spacer(modifier = Modifier.height(4.dp))

                            Row(
                                modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Text(formatDuration(displayPosition), color = TextSecondary, fontSize = 11.sp, modifier = Modifier.width(38.dp))
                                val frac = if (displayDuration > 0L) (displayPosition.toFloat() / displayDuration).coerceIn(0f, 1f) else 0f
                                Box(modifier = Modifier.weight(1f).padding(horizontal = 8.dp)) {
                                    DesktopSeekBar(progress = frac) { newFrac ->
                                        if (displayDuration > 0L) {
                                            val newPos = (newFrac * displayDuration).toLong()
                                            val target = lanSyncManager.activeTargetDevice
                                            if (target != null) {
                                                uiScope.launch { lanSyncManager.sendPacket(target, LanPacket(type = "CMD_SEEK", positionMs = newPos)) }
                                            } else {
                                                audioPlayer.seekTo(newPos)
                                            }
                                        }
                                    }
                                }
                                Text(formatDuration(displayDuration), color = TextSecondary, fontSize = 11.sp, modifier = Modifier.width(38.dp))
                            }
                        }

                        // Right: Expand Stage, Sleep Timer, Queue, Devices, Volume
                        Row(
                            modifier = Modifier.weight(0.28f),
                            horizontalArrangement = Arrangement.End,
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            IconButton(onClick = { isStageExpanded = !isStageExpanded }, modifier = Modifier.size(34.dp)) {
                                Icon(
                                    imageVector = if (isStageExpanded) Icons.Default.FullscreenExit else Icons.Default.Fullscreen,
                                    contentDescription = "Expand Now Playing",
                                    tint = if (isStageExpanded) SpotifyGreen else TextSecondary,
                                    modifier = Modifier.size(20.dp)
                                )
                            }
                            IconButton(onClick = { showSleepDialog = true }, modifier = Modifier.size(34.dp)) {
                                Icon(
                                    imageVector = Icons.Default.Bedtime,
                                    contentDescription = "Sleep Timer",
                                    tint = if (sleepRemainingSec > 0 || sleepAfterSong) SpotifyGreen else TextSecondary,
                                    modifier = Modifier.size(19.dp)
                                )
                            }
                            IconButton(onClick = {
                                rightPanelMode = if (rightPanelMode == RightPanelMode.QUEUE) RightPanelMode.NONE else RightPanelMode.QUEUE
                            }, modifier = Modifier.size(34.dp)) {
                                Icon(
                                    imageVector = Icons.AutoMirrored.Filled.QueueMusic,
                                    contentDescription = "Queue",
                                    tint = if (rightPanelMode == RightPanelMode.QUEUE) SpotifyGreen else TextSecondary,
                                    modifier = Modifier.size(20.dp)
                                )
                            }
                            IconButton(onClick = {
                                rightPanelMode = if (rightPanelMode == RightPanelMode.DEVICES) RightPanelMode.NONE else RightPanelMode.DEVICES
                            }, modifier = Modifier.size(34.dp)) {
                                Icon(
                                    imageVector = Icons.Default.Devices,
                                    contentDescription = "Connect to a Device",
                                    tint = if (activeRemoteDevice != null || lanSyncManager.discoveredDevices.isNotEmpty() || rightPanelMode == RightPanelMode.DEVICES) SpotifyGreen else TextSecondary,
                                    modifier = Modifier.size(20.dp)
                                )
                            }
                            IconButton(onClick = { audioPlayer.toggleMute() }, modifier = Modifier.size(34.dp)) {
                                Icon(
                                    imageVector = if (audioPlayer.isMuted || audioPlayer.volume == 0f) Icons.AutoMirrored.Filled.VolumeOff else Icons.AutoMirrored.Filled.VolumeUp,
                                    contentDescription = "Mute",
                                    tint = TextSecondary,
                                    modifier = Modifier.size(20.dp)
                                )
                            }
                            Slider(
                                value = if (audioPlayer.isMuted) 0f else audioPlayer.volume,
                                onValueChange = { audioPlayer.setPlayerVolume(it) },
                                valueRange = 0f..1f,
                                modifier = Modifier.width(88.dp),
                                colors = SliderDefaults.colors(
                                    thumbColor = TextPrimary,
                                    activeTrackColor = SpotifyGreen,
                                    inactiveTrackColor = CardElevated
                                )
                            )
                        }
                    }
                }
            }
        }

        // Floating Action Confirmation Pill
        AnimatedVisibility(
            visible = toastMessage != null,
            enter = fadeIn(tween(150)),
            exit = fadeOut(tween(200)),
            modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = 110.dp)
        ) {
            toastMessage?.let { msg ->
                Surface(color = Color(0xFF282828), shape = RoundedCornerShape(50), shadowElevation = 8.dp) {
                    Row(
                        modifier = Modifier.padding(horizontal = 18.dp, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Box(modifier = Modifier.size(8.dp).clip(CircleShape).background(SpotifyGreen))
                        Spacer(modifier = Modifier.width(8.dp))
                        Text(msg, color = TextPrimary, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
                    }
                }
            }
        }
    }

    // Sleep Timer Dialog
    if (showSleepDialog) {
        AlertDialog(
            onDismissRequest = { showSleepDialog = false },
            containerColor = CardElevated,
            title = { Text("Sleep Timer", color = TextPrimary) },
            text = {
                Column {
                    listOf(15, 30, 45, 60).forEach { mins ->
                        TextButton(onClick = {
                            sleepAfterSong = false
                            sleepRemainingSec = mins * 60
                            showSleepDialog = false
                            showToast("Sleep Timer: $mins min")
                        }, modifier = Modifier.fillMaxWidth()) {
                            Text("$mins minutes", color = TextPrimary)
                        }
                    }
                    TextButton(onClick = {
                        sleepRemainingSec = 0
                        sleepAfterSong = true
                        showSleepDialog = false
                        showToast("Sleep Timer: End of track")
                    }, modifier = Modifier.fillMaxWidth()) {
                        Text("End of current track", color = SpotifyGreen)
                    }
                    if (sleepRemainingSec > 0 || sleepAfterSong) {
                        TextButton(onClick = {
                            sleepRemainingSec = 0
                            sleepAfterSong = false
                            showSleepDialog = false
                            showToast("Sleep Timer: Off")
                        }, modifier = Modifier.fillMaxWidth()) {
                            Text("Turn off timer", color = Color.Red)
                        }
                    }
                }
            },
            confirmButton = {}
        )
    }

    // Create Playlist Dialog
    if (showCreatePlaylistDialog) {
        var newName by remember { mutableStateOf("") }
        AlertDialog(
            onDismissRequest = { showCreatePlaylistDialog = false },
            containerColor = CardElevated,
            title = { Text("New Playlist", color = TextPrimary) },
            text = {
                OutlinedTextField(
                    value = newName,
                    onValueChange = { newName = it },
                    placeholder = { Text("Playlist name", color = TextSecondary) },
                    singleLine = true
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    if (newName.isNotBlank()) {
                        val updated = playlists + UserPlaylist(UUID.randomUUID().toString(), newName.trim(), emptyList())
                        playlists = updated
                        StorageHelper.savePlaylists(updated)
                        showCreatePlaylistDialog = false
                        showToast("Created '${newName.trim()}'")
                    }
                }) {
                    Text("Create", color = SpotifyGreen, fontWeight = FontWeight.Bold)
                }
            }
        )
    }

    // Add Song to Playlist Dialog
    songForPlaylistDialog?.let { targetSong ->
        AlertDialog(
            onDismissRequest = { songForPlaylistDialog = null },
            containerColor = CardElevated,
            title = { Text("Add to Playlist", color = TextPrimary) },
            text = {
                if (playlists.isEmpty()) {
                    Text("Create a playlist in the left sidebar first.", color = TextSecondary)
                } else {
                    Column {
                        playlists.forEach { pl ->
                            TextButton(onClick = {
                                val updated = playlists.map {
                                    if (it.id == pl.id && !it.songPaths.contains(targetSong.path)) {
                                        it.copy(songPaths = it.songPaths + targetSong.path)
                                    } else it
                                }
                                playlists = updated
                                StorageHelper.savePlaylists(updated)
                                songForPlaylistDialog = null
                                showToast("Added to ${pl.name}")
                            }, modifier = Modifier.fillMaxWidth()) {
                                Text(pl.name, color = TextPrimary)
                            }
                        }
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = { songForPlaylistDialog = null }) {
                    Text("Close", color = SpotifyGreen)
                }
            }
        )
    }
}

@Composable
fun SidebarNavItem(
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    label: String,
    selected: Boolean,
    onClick: () -> Unit
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(8.dp))
            .background(if (selected) CardElevated else Color.Transparent)
            .clickable { onClick() }
            .padding(horizontal = 12.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Icon(icon, contentDescription = null, tint = if (selected) SpotifyGreen else TextSecondary, modifier = Modifier.size(20.dp))
        Spacer(modifier = Modifier.width(12.dp))
        Text(
            text = label,
            color = if (selected) SpotifyGreen else TextPrimary,
            fontWeight = if (selected) FontWeight.Bold else FontWeight.Medium,
            fontSize = 14.sp
        )
    }
}

@Composable
fun ExpandedCoverStage(
    song: Song,
    isPlaying: Boolean,
    activeDeviceName: String?,
    onCollapse: () -> Unit
) {
    var targetColorPair by remember { mutableStateOf(Pair(Color(0xFF144B27), Color(0xFF0A2E17))) }

    LaunchedEffect(song.path) {
        if (!song.path.startsWith("remote://")) {
            targetColorPair = StorageHelper.extractCoverAccentColors(song.path)
        }
    }

    val animatedPrimary by animateColorAsState(targetColorPair.first, tween(650))
    val animatedSecondary by animateColorAsState(targetColorPair.second, tween(650))

    val infiniteTransition = rememberInfiniteTransition()
    val driftPhase by infiniteTransition.animateFloat(
        initialValue = 0f,
        targetValue = 1f,
        animationSpec = infiniteRepeatable(tween(7000, easing = FastOutSlowInEasing), RepeatMode.Reverse)
    )
    val playMotionScale by animateFloatAsState(if (isPlaying) 1f else 0f, tween(600))

    Box(modifier = Modifier.fillMaxSize().background(AmoledBlack)) {
        Canvas(modifier = Modifier.fillMaxSize()) {
            val w = size.width
            val h = size.height
            val phase = driftPhase * playMotionScale

            drawRect(
                brush = Brush.verticalGradient(
                    0.0f to animatedSecondary,
                    0.65f to Color(0xFF060606),
                    1.0f to AmoledBlack
                )
            )

            val c1 = Offset(w * (0.42f + 0.16f * phase), h * (0.40f + 0.06f * (1f - phase)))
            drawCircle(
                brush = Brush.radialGradient(
                    colors = listOf(animatedPrimary.copy(alpha = 0.65f), animatedPrimary.copy(alpha = 0.18f), Color.Transparent),
                    center = c1,
                    radius = w * 0.55f
                ),
                center = c1,
                radius = w * 0.55f
            )
        }

        IconButton(
            onClick = onCollapse,
            modifier = Modifier.align(Alignment.TopEnd).padding(20.dp)
        ) {
            Icon(Icons.Default.KeyboardArrowDown, contentDescription = "Back to List", tint = TextPrimary, modifier = Modifier.size(32.dp))
        }

        Column(
            modifier = Modifier.align(Alignment.Center).padding(32.dp),
            horizontalAlignment = Alignment.CenterHorizontally
        ) {
            Text(
                text = if (activeDeviceName != null) "PLAYING ON ${activeDeviceName.uppercase()}" else "NOW PLAYING",
                color = if (activeDeviceName != null) SpotifyGreen else TextPrimary.copy(alpha = 0.8f),
                fontSize = 12.sp,
                fontWeight = FontWeight.Bold,
                letterSpacing = 1.5.sp
            )
            Spacer(modifier = Modifier.height(24.dp))
            DesktopAlbumArt(path = song.path, sizeDp = 320)
            Spacer(modifier = Modifier.height(28.dp))
            Text(song.title, color = TextPrimary, fontSize = 28.sp, fontWeight = FontWeight.Bold, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Spacer(modifier = Modifier.height(6.dp))
            Text(song.artist, color = TextSecondary, fontSize = 16.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

@Composable
fun DesktopSeekBar(
    progress: Float,
    onSeekFraction: (Float) -> Unit
) {
    var isDragging by remember { mutableStateOf(false) }
    var dragFraction by remember { mutableFloatStateOf(progress) }

    val displayFraction = if (isDragging) dragFraction else progress
    val trackHeight = if (isDragging) 5.dp else 3.dp
    val thumbSize = if (isDragging) 14.dp else 10.dp

    BoxWithConstraints(
        modifier = Modifier
            .fillMaxWidth()
            .height(22.dp)
            .pointerInput(Unit) {
                detectTapGestures { offset ->
                    val widthPx = size.width.toFloat().coerceAtLeast(1f)
                    onSeekFraction((offset.x / widthPx).coerceIn(0f, 1f))
                }
            }
            .pointerInput(Unit) {
                detectHorizontalDragGestures(
                    onDragStart = { offset ->
                        isDragging = true
                        val widthPx = size.width.toFloat().coerceAtLeast(1f)
                        dragFraction = (offset.x / widthPx).coerceIn(0f, 1f)
                    },
                    onDragEnd = {
                        onSeekFraction(dragFraction)
                        isDragging = false
                    },
                    onDragCancel = { isDragging = false },
                    onHorizontalDrag = { change, _ ->
                        change.consume()
                        val widthPx = size.width.toFloat().coerceAtLeast(1f)
                        dragFraction = (change.position.x / widthPx).coerceIn(0f, 1f)
                    }
                )
            },
        contentAlignment = Alignment.CenterStart
    ) {
        val totalWidth = maxWidth
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .height(trackHeight)
                .clip(RoundedCornerShape(50))
                .background(Color.White.copy(alpha = 0.25f))
        )
        Box(
            modifier = Modifier
                .width(totalWidth * displayFraction)
                .height(trackHeight)
                .clip(RoundedCornerShape(50))
                .background(if (isDragging) SpotifyGreen else TextPrimary)
        )
        val thumbOffset = (totalWidth * displayFraction - thumbSize / 2).coerceIn(0.dp, (totalWidth - thumbSize).coerceAtLeast(0.dp))
        Box(
            modifier = Modifier
                .offset(x = thumbOffset)
                .size(thumbSize)
                .clip(CircleShape)
                .background(TextPrimary)
        )
    }
}

@Composable
fun DesktopAlbumArt(path: String, sizeDp: Int) {
    var bitmap by remember(path) { mutableStateOf<ImageBitmap?>(null) }

    LaunchedEffect(path) {
        if (!path.startsWith("remote://")) {
            bitmap = StorageHelper.loadAlbumArt(path)
        }
    }

    Box(
        modifier = Modifier
            .size(sizeDp.dp)
            .clip(RoundedCornerShape(if (sizeDp > 120) 16.dp else 8.dp))
            .background(CardElevated),
        contentAlignment = Alignment.Center
    ) {
        if (bitmap != null) {
            Image(
                bitmap = bitmap!!,
                contentDescription = null,
                contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize()
            )
        } else {
            Icon(
                imageVector = Icons.Default.MusicNote,
                contentDescription = null,
                tint = SpotifyGreen,
                modifier = Modifier.size((sizeDp * 0.45).dp)
            )
        }
    }
}

fun formatDuration(ms: Long): String {
    if (ms <= 0L) return "0:00"
    val minutes = TimeUnit.MILLISECONDS.toMinutes(ms)
    val seconds = TimeUnit.MILLISECONDS.toSeconds(ms) % 60
    return String.format("%d:%02d", minutes, seconds)
}
EOF

echo "Generating Gradle Wrapper..."
gradle wrapper --gradle-version 8.9
chmod +x gradlew
echo "Windows Desktop Project ready!"
