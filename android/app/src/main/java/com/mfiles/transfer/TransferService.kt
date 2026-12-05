package com.mfiles.transfer

import android.app.*
import android.content.*
import android.media.MediaScannerConnection
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.*
import android.provider.MediaStore
import android.provider.OpenableColumns
import androidx.core.content.ContextCompat
import org.json.JSONArray
import org.json.JSONObject
import java.io.*
import java.net.*
import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

data class PeerInfo(
    val deviceId: String,
    val name: String,
    val ip: String,
    val port: Int,
    val pairCode: String,
    val connected: Boolean = false,
    val onlineInLan: Boolean = false
)

data class DiscoveredDevice(
    val deviceId: String,
    val name: String,
    val ip: String,
    val port: Int,
    val lastSeenMs: Long,
    val udpPort: Int = Constants.DISCOVERY_UDP_PORT
)

data class ProgressState(
    val active: Boolean = false,
    val isSending: Boolean = true,
    val label: String = "",
    val percent: Int = 0
)

class TransferService : Service() {

    companion object {
        private const val ACTION_HEARTBEAT_ALARM = "com.mfiles.transfer.ACTION_HEARTBEAT_ALARM"
        private const val HEARTBEAT_ALARM_REQ_CODE = 2026
    }

    inner class LocalBinder : Binder() {
        fun getService(): TransferService = this@TransferService
    }

    private val binder = LocalBinder()
    private val ioPool = Executors.newCachedThreadPool()
    private val running = AtomicBoolean(false)
    @Volatile private var serverSocket: ServerSocket? = null
    private var udpSocket: DatagramSocket? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var cpuWakeLock: PowerManager.WakeLock? = null
    @Volatile private var hasWifiOrLan = true
    @Volatile private var isAppInBackground = false
    @Volatile private var isSuspendedForPower = false
    private var networkCallback: android.net.ConnectivityManager.NetworkCallback? = null

    /**
     * 省电策略：仅在正在发送/接收文件期间持有 CPU 唤醒锁与低延迟 Wi-Fi 锁，
     * 传输结束后立即释放，避免系统弹出“后台高耗电”提醒。
     */
    private fun setTransferWakeLocks(active: Boolean) {
        try {
            if (active) {
                if (wifiLock == null) {
                    val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                    @Suppress("DEPRECATION")
                    val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                    } else {
                        WifiManager.WIFI_MODE_FULL_HIGH_PERF
                    }
                    wifiLock = wm?.createWifiLock(mode, "MFiles:TransferWifiLock")?.apply {
                        setReferenceCounted(false)
                    }
                }
                if (wifiLock?.isHeld != true) wifiLock?.acquire()

                if (cpuWakeLock == null) {
                    val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
                    cpuWakeLock = pm?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "MFiles:TransferCpuLock")?.apply {
                        setReferenceCounted(false)
                    }
                }
                if (cpuWakeLock?.isHeld != true) cpuWakeLock?.acquire(30 * 60 * 1000L)
            } else {
                if (wifiLock?.isHeld == true) wifiLock?.release()
                if (cpuWakeLock?.isHeld == true) cpuWakeLock?.release()
            }
        } catch (_: Exception) {}
    }

    private fun checkCurrentWifiOrLanAvailable(): Boolean {
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? android.net.ConnectivityManager ?: return false
        val networks = cm.allNetworks
        for (net in networks) {
            val caps = cm.getNetworkCapabilities(net) ?: continue
            if (caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) ||
                caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_ETHERNET)) {
                return true
            }
        }
        return false
    }

    fun setAppInBackground(inBg: Boolean) {
        isAppInBackground = inBg
        evaluatePowerSleepState()
    }

    private fun evaluatePowerSleepState() {
        hasWifiOrLan = checkCurrentWifiOrLanAvailable()
        val isTransferActive = (activeSendTaskId != 0L) || sessions.values.any { it.recvTaskId != 0L }
        val shouldSuspend = !hasWifiOrLan && (isScreenOff || isAppInBackground) && !isTransferActive

        if (shouldSuspend) {
            if (!isSuspendedForPower) {
                isSuspendedForPower = true
                cancelHeartbeatAlarm()
                try {
                    if (multicastLock?.isHeld == true) multicastLock?.release()
                } catch (_: Exception) {}
                for (sess in sessions.values.toList()) {
                    sessions.remove(sess.info.deviceId, sess)
                    closeSession(sess)
                }
                discovered.clear()
                onPeersUpdated?.invoke()
                onDiscoveryUpdated?.invoke()
            }
        } else if (isSuspendedForPower) {
            isSuspendedForPower = false
            acquireMulticastLock()
            lastBroadcastSentMs = 0L
            ioPool.execute { reconnectLastPeerIfNeeded() }
        }
    }

    lateinit var identity: LocalIdentity
    private val sessions = ConcurrentHashMap<String, PeerSession>()
    private val discovered = ConcurrentHashMap<String, DiscoveredDevice>()
    private val abortRequested = AtomicBoolean(false)
    @Volatile private var activeSendTaskId = 0L
    private val activeSendTargetIds = ConcurrentHashMap.newKeySet<String>()
    private val abortedSendTargetIds = ConcurrentHashMap.newKeySet<String>()
    @Volatile private var peerAbortedSend = false
    private val connectingEndpoints = ConcurrentHashMap.newKeySet<String>()
    private val lastUnpairPushMs = ConcurrentHashMap<String, Long>()

    @Volatile private var isScreenOff = false
    @Volatile private var lastBroadcastSentMs = 0L
    @Volatile var isManualScanning = false

    private val heartbeatAlarmReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action != ACTION_HEARTBEAT_ALARM) return
            if (!running.get() || isSuspendedForPower || sessions.isEmpty()) return

            // 申请 1.5 秒短时脉冲唤醒锁，确保在 CPU 深度休眠唤醒后完整发完心跳包再恢复休眠
            val pulseLock = try {
                val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
                pm?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "MFiles:HeartbeatPulse")?.apply {
                    setReferenceCounted(false)
                    acquire(1500L)
                }
            } catch (_: Exception) { null }

            ioPool.execute {
                try {
                    performHeartbeatCheckAndSend()
                } finally {
                    if (running.get() && sessions.isNotEmpty() && !isSuspendedForPower) {
                        scheduleNextHeartbeatAlarm()
                    }
                    try {
                        if (pulseLock?.isHeld == true) pulseLock.release()
                    } catch (_: Exception) {}
                }
            }
        }
    }

    private fun buildHeartbeatAlarmPendingIntent(): PendingIntent {
        val intent = Intent(ACTION_HEARTBEAT_ALARM).setPackage(packageName)
        return PendingIntent.getBroadcast(
            this,
            HEARTBEAT_ALARM_REQ_CODE,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun scheduleNextHeartbeatAlarm() {
        if (!running.get() || isSuspendedForPower || sessions.isEmpty()) {
            cancelHeartbeatAlarm()
            return
        }
        try {
            val am = getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
            val triggerAt = SystemClock.elapsedRealtime() + Constants.HEARTBEAT_MS
            val pi = buildHeartbeatAlarmPendingIntent()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                if (am.canScheduleExactAlarms()) {
                    am.setExactAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, triggerAt, pi)
                } else {
                    am.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, triggerAt, pi)
                }
            } else {
                am.setExactAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, triggerAt, pi)
            }
        } catch (_: Exception) {}
    }

    private fun cancelHeartbeatAlarm() {
        try {
            val am = getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
            am.cancel(buildHeartbeatAlarmPendingIntent())
        } catch (_: Exception) {}
    }

    private fun performHeartbeatCheckAndSend() {
        val now = System.currentTimeMillis()
        for (sess in sessions.values.toList()) {
            if (now - sess.lastRecvMs > Constants.RECV_TIMEOUT_MS) {
                sessions.remove(sess.info.deviceId, sess)
                closeSession(sess)
                log("设备 ${sess.info.name} 心跳超时，已断开")
                onPeersUpdated?.invoke()
                onDiscoveryUpdated?.invoke()
            } else if (now - sess.lastSendMs >= Constants.HEARTBEAT_MS - 1000L) {
                sendEncryptedFrame(sess, byteArrayOf(0x08))
            }
        }
        if (sessions.isEmpty()) {
            cancelHeartbeatAlarm()
        }
    }

    private val screenReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            when (intent?.action) {
                Intent.ACTION_SCREEN_OFF -> {
                    isScreenOff = true
                    if (sessions.isEmpty()) {
                        try {
                            if (multicastLock?.isHeld == true) multicastLock?.release()
                        } catch (_: Exception) {}
                    } else {
                        scheduleNextHeartbeatAlarm()
                    }
                    evaluatePowerSleepState()
                }
                Intent.ACTION_SCREEN_ON -> {
                    isScreenOff = false
                    evaluatePowerSleepState()
                    if (!isSuspendedForPower) {
                        acquireMulticastLock()
                        lastBroadcastSentMs = 0L
                        ioPool.execute { reconnectLastPeerIfNeeded() }
                    }
                }
            }
        }
    }

    var onPeersUpdated: (() -> Unit)? = null
    var onPeerConnected: (() -> Unit)? = null
    var onConnectFailed: (() -> Unit)? = null
    var onDiscoveryUpdated: (() -> Unit)? = null
    var onProgressUpdated: ((ProgressState) -> Unit)? = null
    var onLog: ((String) -> Unit)? = null

    class PeerSession(
        val socket: Socket,
        var info: PeerInfo,
        val outStream: DataOutputStream = DataOutputStream(BufferedOutputStream(socket.getOutputStream()))
    ) {
        val sendLock = Any()
        val recvLock = Any()
        @Volatile var localGracefulDisconnect = false
        @Volatile var superseded = false
        @Volatile var abortedRecvTaskId = 0L
        @Volatile var alive = true
        @Volatile var lastSendMs = System.currentTimeMillis()
        @Volatile var lastRecvMs = System.currentTimeMillis()
        var recvTaskId = 0L
        var recvFileIndex = -1
        var currentOutStream: OutputStream? = null
        var currentTempUri: Uri? = null
        var currentTempFile: File? = null
        var currentSavedName = ""
        var recvTotalBytes = 0L
        var recvDoneBytes = 0L
    }

    override fun onCreate() {
        super.onCreate()
        identity = DeviceIdentity.get(this)
        acquireMulticastLock()
        startForegroundNotification()
        ContextCompat.registerReceiver(
            this,
            heartbeatAlarmReceiver,
            IntentFilter(ACTION_HEARTBEAT_ALARM),
            ContextCompat.RECEIVER_NOT_EXPORTED
        )
        startEngine()
        Thread({
            try {
                HistoryDatabase.getInstance(this@TransferService).initializeAndPrune()
            } catch (_: Exception) {}
        }, "MFilesHistoryDbInit").start()
        ioPool.execute { cleanupResidualTempFiles() }
        registerReceiver(screenReceiver, IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_SCREEN_ON)
        })
        hasWifiOrLan = checkCurrentWifiOrLanAvailable()
        try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? android.net.ConnectivityManager
            val req = android.net.NetworkRequest.Builder()
                .addTransportType(android.net.NetworkCapabilities.TRANSPORT_WIFI)
                .addTransportType(android.net.NetworkCapabilities.TRANSPORT_ETHERNET)
                .build()
            val cb = object : android.net.ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: android.net.Network) {
                    evaluatePowerSleepState()
                }
                override fun onLost(network: android.net.Network) {
                    evaluatePowerSleepState()
                }
            }
            networkCallback = cb
            cm?.registerNetworkCallback(req, cb)
        } catch (_: Exception) {}
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder = binder

    override fun onDestroy() {
        running.set(false)
        cancelHeartbeatAlarm()
        try { unregisterReceiver(heartbeatAlarmReceiver) } catch (_: Exception) {}
        try {
            networkCallback?.let {
                val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? android.net.ConnectivityManager
                cm?.unregisterNetworkCallback(it)
            }
        } catch (_: Exception) {}
        try { unregisterReceiver(screenReceiver) } catch (_: Exception) {}
        try { serverSocket?.close() } catch (_: Exception) {}
        try { udpSocket?.close() } catch (_: Exception) {}
        try {
            if (multicastLock?.isHeld == true) multicastLock?.release()
        } catch (_: Exception) {}
        setTransferWakeLocks(false)
        wifiLock = null
        cpuWakeLock = null
        sessions.values.forEach { closeSession(it) }
        sessions.clear()
        ioPool.shutdownNow()
        super.onDestroy()
    }

    private fun acquireMulticastLock() {
        try {
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            multicastLock = wm?.createMulticastLock("MFilesDiscoveryLock")?.apply {
                setReferenceCounted(false)
                acquire()
            }
        } catch (_: Exception) {}
    }

    private fun startForegroundNotification() {
        val channelId = "mfiles_transfer_channel"
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            nm.createNotificationChannel(
                NotificationChannel(channelId, "传送门 传输服务", NotificationManager.IMPORTANCE_LOW)
            )
        }
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pendingIntent = PendingIntent.getActivity(
            this,
            101,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val notif = Notification.Builder(this, channelId)
            .setContentTitle("传送门 跨路由传输运行中")
            .setContentText("本机固定配对码：${identity.pairCode} | 端口：${getListenPort()}")
            .setSmallIcon(android.R.drawable.stat_sys_upload_done)
            .setContentIntent(pendingIntent)
            .setOngoing(true)
            .build()
        startForeground(101, notif)
    }

    private val serviceLogs = ArrayDeque<String>()

    private fun log(msg: String) {
        val ts = java.text.SimpleDateFormat("HH:mm:ss", java.util.Locale.getDefault()).format(java.util.Date())
        val line = "[$ts] $msg"
        synchronized(serviceLogs) {
            serviceLogs.addFirst(line)
            while (serviceLogs.size > 1000) serviceLogs.removeLast()
        }
        onLog?.invoke(line)
    }

    fun getServiceLogs(): List<String> = synchronized(serviceLogs) { serviceLogs.toList() }

    fun sanitizeDeviceName(raw: String): String {
        val sb = StringBuilder()
        var i = 0
        var count = 0
        while (i < raw.length && count < 20) {
            val cp = raw.codePointAt(i)
            val charCount = Character.charCount(cp)
            if (!Character.isISOControl(cp) && cp != 0x2028 && cp != 0x2029 && cp != 0xFFFC && cp != 0xFFFD) {
                sb.appendCodePoint(cp)
                count++
            }
            i += charCount
        }
        return sb.toString()
    }

    fun getListenPort(): Int {
        val prefs = getSharedPreferences("mfiles_prefs", Context.MODE_PRIVATE)
        val saved = prefs.getInt("listen_port", Constants.DEFAULT_PORT)
        return if (saved in 1024..65535) saved else Constants.DEFAULT_PORT
    }

    fun setListenPort(newPort: Int): Boolean {
        if (newPort !in 1024..65535) return false
        val oldPort = getListenPort()
        getSharedPreferences("mfiles_prefs", Context.MODE_PRIVATE)
            .edit().putInt("listen_port", newPort).apply()
        if (oldPort != newPort) {
            restartTcpListener()
            updateForegroundNotification()
            lastBroadcastSentMs = 0L
        }
        return true
    }

    private fun updateForegroundNotification() {
        val channelId = "mfiles_transfer_channel"
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pendingIntent = PendingIntent.getActivity(
            this,
            101,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val notif = Notification.Builder(this, channelId)
            .setContentTitle("传送门 跨路由传输运行中")
            .setContentText("本机固定配对码：${identity.pairCode} | 端口：${getListenPort()}")
            .setSmallIcon(android.R.drawable.stat_sys_upload_done)
            .setContentIntent(pendingIntent)
            .setOngoing(true)
            .build()
        nm.notify(101, notif)
    }

    private fun startTcpListenerLoop(port: Int) {
        ioPool.execute {
            try {
                val ss = ServerSocket().apply {
                    reuseAddress = true
                    bind(InetSocketAddress(port))
                }
                serverSocket = ss
                log("${Constants.APP_NAME} ${BuildConfig.VERSION_NAME} 服务已启动，配对码：${identity.pairCode}")
                reconnectLastPeerIfNeeded()
                while (running.get() && serverSocket === ss && !ss.isClosed) {
                    val cs = ss.accept() ?: break
                    val remoteIp = (cs.remoteSocketAddress as? InetSocketAddress)?.address?.hostAddress ?: ""
                    ioPool.execute { handleSocket(cs, remoteIp, false, "") }
                }
            } catch (e: Exception) {
                if (running.get() && serverSocket?.isClosed != true) {
                    log("端口 $port 监听异常：${e.message}")
                }
            }
        }
    }

    private fun restartTcpListener() {
        try { serverSocket?.close() } catch (_: Exception) {}
        serverSocket = null
        if (running.get()) {
            startTcpListenerLoop(getListenPort())
        }
    }

    fun getDeviceName(): String {
        val prefs = getSharedPreferences("mfiles_prefs", Context.MODE_PRIVATE)
        val saved = prefs.getString("custom_device_name", null)
        if (saved != null) {
            val cleaned = sanitizeDeviceName(saved).trim()
            if (cleaned.isNotEmpty()) return cleaned
        }
        val fallback = sanitizeDeviceName(identity.deviceName.trim())
        return fallback.ifEmpty { "Android" }
    }

    fun setDeviceName(raw: String): String {
        val prefs = getSharedPreferences("mfiles_prefs", Context.MODE_PRIVATE)
        val cleaned = sanitizeDeviceName(raw).trim()
        val finalName = if (cleaned.isEmpty()) {
            prefs.edit().remove("custom_device_name").apply()
            getDeviceName()
        } else {
            prefs.edit().putString("custom_device_name", cleaned).apply()
            cleaned
        }
        lastBroadcastSentMs = 0L
        ioPool.execute {
            try {
                val idBytes = identity.deviceId.toByteArray(Charsets.UTF_8)
                val nameBytes = finalName.toByteArray(Charsets.UTF_8)
                val out = ByteArrayOutputStream().apply {
                    write("MFDP".toByteArray(Charsets.UTF_8))
                    write((getListenPort() shr 8) and 0xFF)
                    write(getListenPort() and 0xFF)
                    write(idBytes.size); write(idBytes)
                    write(nameBytes.size); write(nameBytes)
                    write(0x00)
                    appendPairedIdsExtension(this)
                }.toByteArray()
                for (bAddr in getAllBroadcastAddresses()) {
                    try {
                        udpSocket?.send(DatagramPacket(out, out.size, bAddr, Constants.DISCOVERY_UDP_PORT))
                    } catch (_: Exception) {}
                }
            } catch (_: Exception) {}
        }
        return finalName
    }

    private fun triggerHaptic() {
        try {
            val vibrator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                (getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager)?.defaultVibrator
            } else {
                @Suppress("DEPRECATION")
                getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
            } ?: return
            if (!vibrator.hasVibrator()) return
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                vibrator.vibrate(VibrationEffect.createOneShot(45L, 255))
            } else {
                @Suppress("DEPRECATION")
                vibrator.vibrate(45L)
            }
        } catch (_: Exception) {}
    }

    private fun appendPairedIdsExtension(out: ByteArrayOutputStream) {
        val ids = getSavedPeers().map { it.deviceId }.filter { it.isNotEmpty() }.take(20)
        out.write(0x01)
        out.write(ids.size)
        for (pid in ids) {
            val b = pid.toByteArray(Charsets.UTF_8)
            val len = minOf(b.size, 255)
            out.write(len)
            out.write(b, 0, len)
        }
    }

    private fun invalidateStalePairingFromRemote(deviceId: String, deviceName: String) {
        val wasPaired = getSavedPeers().any { it.deviceId == deviceId }
        val activeSess = sessions.remove(deviceId)
        if (sessions.isEmpty()) {
            cancelHeartbeatAlarm()
        }
        if (activeSess != null) {
            closeSession(activeSess)
        }
        if (wasPaired) {
            removePeerLocally(deviceId)
            log("检测到设备 $deviceName 已重置或解除配对，已自动清除本机配对记录")
            onPeersUpdated?.invoke()
            onDiscoveryUpdated?.invoke()
        }
    }

    private fun getAllBroadcastAddresses(): List<InetAddress> {
        val set = LinkedHashSet<InetAddress>()
        try {
            NetworkInterface.getNetworkInterfaces()?.toList()?.forEach { nif ->
                if (nif.isUp && !nif.isLoopback) {
                    nif.interfaceAddresses.forEach { ia ->
                        ia.broadcast?.let { set.add(it) }
                    }
                }
            }
        } catch (_: Exception) {}
        try {
            set.add(InetAddress.getByName("255.255.255.255"))
        } catch (_: Exception) {}
        for (p in getSavedPeers()) {
            try {
                if (p.ip.isNotEmpty()) set.add(InetAddress.getByName(p.ip))
            } catch (_: Exception) {}
        }
        return set.toList()
    }

    private fun sendMfcrReverseConnect(targetIp: String, targetUdpPort: Int) {
        if (targetIp.isEmpty() || targetUdpPort <= 0) return
        try {
            val idB = identity.deviceId.toByteArray(Charsets.UTF_8)
            val pkt = ByteArrayOutputStream().apply {
                write("MFCR".toByteArray(Charsets.UTF_8))
                write((getListenPort() shr 8) and 0xFF)
                write(getListenPort() and 0xFF)
                write(idB.size)
                write(idB)
            }.toByteArray()
            udpSocket?.send(DatagramPacket(pkt, pkt.size, InetAddress.getByName(targetIp), targetUdpPort))
        } catch (_: Exception) {}
    }

    private fun startEngine() {
        if (!running.compareAndSet(false, true)) return

        startTcpListenerLoop(getListenPort())

        ioPool.execute {
            try {
                udpSocket = DatagramSocket(null).apply {
                    reuseAddress = true
                    broadcast = true
                    bind(InetSocketAddress(Constants.DISCOVERY_UDP_PORT))
                }
                val buf = ByteArray(1024)
                while (running.get()) {
                    val pkt = DatagramPacket(buf, buf.size)
                    udpSocket?.receive(pkt) ?: break
                    if (pkt.length < 7) continue

                    val senderIp = pkt.address.hostAddress ?: ""
                    val senderUdpPort = if (pkt.port > 0) pkt.port else Constants.DISCOVERY_UDP_PORT

                    // 处理跨路由反向连接请求 MFCR
                    if (buf[0] == 'M'.code.toByte() && buf[1] == 'F'.code.toByte() &&
                        buf[2] == 'C'.code.toByte() && buf[3] == 'R'.code.toByte()) {
                        val senderTcpPort = ((buf[4].toInt() and 0xFF) shl 8) or (buf[5].toInt() and 0xFF)
                        val reqIdLen = buf[6].toInt() and 0xFF
                        if (7 + reqIdLen <= pkt.length) {
                            val reqDevId = String(buf, 7, reqIdLen, Charsets.UTF_8).trim()
                            if (reqDevId.isNotEmpty() && reqDevId != identity.deviceId && !isPeerUnpaired(reqDevId)) {
                                val saved = getSavedPeers().find { it.deviceId == reqDevId }
                                if (saved != null && sessions[reqDevId]?.alive != true) {
                                    val targetPort = when {
                                        senderTcpPort > 0 -> senderTcpPort
                                        saved.port > 0 -> saved.port
                                        else -> getListenPort()
                                    }
                                    connectToPeer(senderIp, targetPort, saved.pairCode, isAutoReconnect = true)
                                }
                            }
                        }
                        continue
                    }

                    if (pkt.length >= 8 && buf[0] == 'M'.code.toByte() && buf[1] == 'F'.code.toByte() &&
                        buf[2] == 'D'.code.toByte() && buf[3] == 'P'.code.toByte()) {
                        val port = ((buf[4].toInt() and 0xFF) shl 8) or (buf[5].toInt() and 0xFF)
                        var pos = 6
                        val idLen = buf[pos++].toInt() and 0xFF
                        if (pos + idLen + 1 > pkt.length) continue
                        val devId = String(buf, pos, idLen, Charsets.UTF_8); pos += idLen
                        val nameLen = buf[pos++].toInt() and 0xFF
                        if (pos + nameLen > pkt.length) continue
                        val devName = String(buf, pos, nameLen, Charsets.UTF_8); pos += nameLen
                        val isReply = if (pos < pkt.length) (buf[pos++].toInt() and 0xFF) else 0

                        var remoteHasPairedList = false
                        val remotePairedIds = HashSet<String>()
                        if (pos + 2 <= pkt.length && (buf[pos].toInt() and 0xFF) == 0x01) {
                            pos++
                            val count = buf[pos++].toInt() and 0xFF
                            var parsedAll = true
                            for (i in 0 until count) {
                                if (pos >= pkt.length) {
                                    parsedAll = false
                                    break
                                }
                                val itemLen = buf[pos++].toInt() and 0xFF
                                if (pos + itemLen > pkt.length) {
                                    parsedAll = false
                                    break
                                }
                                val pid = String(buf, pos, itemLen, Charsets.UTF_8)
                                if (pid.isNotEmpty()) remotePairedIds.add(pid)
                                pos += itemLen
                            }
                            if (parsedAll) {
                                remoteHasPairedList = true
                            }
                        }

                        if (devId != identity.deviceId) {
                            val prev = discovered[devId]
                            discovered[devId] = DiscoveredDevice(
                                devId, devName, senderIp, port, System.currentTimeMillis(), senderUdpPort
                            )
                            if (prev == null || prev.ip != senderIp || prev.name != devName || prev.port != port) {
                                onDiscoveryUpdated?.invoke()
                                onPeersUpdated?.invoke()
                            }
                            // 原路发回 senderUdpPort，穿透跨路由 NAT 映射端口
                            if (isReply == 0) {
                                try {
                                    val idB = identity.deviceId.toByteArray(Charsets.UTF_8)
                                    val nmB = getDeviceName().toByteArray(Charsets.UTF_8)
                                    val reply = ByteArrayOutputStream().apply {
                                        write("MFDP".toByteArray(Charsets.UTF_8))
                                        write((getListenPort() shr 8) and 0xFF)
                                        write(getListenPort() and 0xFF)
                                        write(idB.size); write(idB)
                                        write(nmB.size); write(nmB)
                                        write(0x01)
                                        appendPairedIdsExtension(this)
                                    }.toByteArray()
                                    udpSocket?.send(DatagramPacket(reply, reply.size, pkt.address, senderUdpPort))
                                } catch (_: Exception) {}
                            }
                            if (remoteHasPairedList &&
                                getSavedPeers().any { it.deviceId == devId } &&
                                !remotePairedIds.contains(identity.deviceId)) {
                                invalidateStalePairingFromRemote(devId, devName)
                            } else if (isPeerUnpaired(devId)) {
                                val nowMs = System.currentTimeMillis()
                                val lastPush = lastUnpairPushMs[devId] ?: 0L
                                if (nowMs - lastPush > 10_000L) {
                                    lastUnpairPushMs[devId] = nowMs
                                    ioPool.execute {
                                        try {
                                            val s = Socket()
                                            val targetPort = if (port > 0) port else getListenPort()
                                            s.connect(InetSocketAddress(senderIp, targetPort), 1500)
                                            val inStm = DataInputStream(BufferedInputStream(s.getInputStream()))
                                            val tmp = PeerSession(s, PeerInfo(devId, devName, senderIp, targetPort, ""))
                                            val idB = identity.deviceId.toByteArray(Charsets.UTF_8)
                                            val nmB = getDeviceName().toByteArray(Charsets.UTF_8)
                                            val ownB = identity.pairCode.toByteArray(Charsets.UTF_8)
                                            val req = ByteArrayOutputStream().apply {
                                                write(0x01)
                                                write(idB.size); write(idB)
                                                write(nmB.size); write(nmB)
                                                write((getListenPort() shr 8) and 0xFF)
                                                write(getListenPort() and 0xFF)
                                                write(0)
                                                write(ownB.size); write(ownB)
                                                write(0x02) // 0x02 = 离线解除配对同步探测
                                            }.toByteArray()
                                            if (sendEncryptedFrame(tmp, req)) {
                                                val ack = recvEncryptedFrame(inStm)
                                                if (ack != null && ack.size >= 2 && ack[0] == 0x02.toByte()) {
                                                    val st = ack[1].toInt() and 0xFF
                                                    if (st == 0x00) {
                                                        if (sendEncryptedFrame(tmp, byteArrayOf(0x0A))) {
                                                            try { Thread.sleep(30) } catch (_: Exception) {}
                                                            clearPeerUnpaired(devId)
                                                        }
                                                    } else if (st == 0x03) {
                                                        clearPeerUnpaired(devId)
                                                    }
                                                }
                                            }
                                            closeSession(tmp)
                                        } catch (_: Exception) {}
                                    }
                                }
                            } else {
                                val lastActiveId = getSharedPreferences("mfiles_peers", Context.MODE_PRIVATE)
                                    .getString("last_active_id", "").orEmpty()
                                if (lastActiveId == devId && sessions[devId]?.alive != true) {
                                    reconnectLastPeerIfNeeded()
                                }
                            }
                        }
                    }
                }
            } catch (_: Exception) {}
        }

        // UDP 广播与前台心跳辅助循环（息屏深睡期由 AlarmManager 精准唤醒驱动）
        ioPool.execute {
            while (running.get()) {
                if (isSuspendedForPower) {
                    Thread.sleep(5_000L)
                    continue
                }

                val now = System.currentTimeMillis()
                val broadcastInterval = when {
                    isScreenOff -> 15_000L
                    sessions.isNotEmpty() -> 10_000L
                    else -> 4_000L
                }
                if (now - lastBroadcastSentMs >= broadcastInterval) {
                    lastBroadcastSentMs = now
                    try {
                        val idBytes = identity.deviceId.toByteArray(Charsets.UTF_8)
                        val nameBytes = getDeviceName().toByteArray(Charsets.UTF_8)
                        val out = ByteArrayOutputStream().apply {
                            write("MFDP".toByteArray(Charsets.UTF_8))
                            write((getListenPort() shr 8) and 0xFF)
                            write(getListenPort() and 0xFF)
                            write(idBytes.size); write(idBytes)
                            write(nameBytes.size); write(nameBytes)
                            write(0x00)
                            appendPairedIdsExtension(this)
                        }.toByteArray()
                        for (bAddr in getAllBroadcastAddresses()) {
                            try {
                                udpSocket?.send(DatagramPacket(out, out.size, bAddr, Constants.DISCOVERY_UDP_PORT))
                            } catch (_: Exception) {}
                        }
                    } catch (_: Exception) {}
                }

                val expireMs = if (isScreenOff) 25_000L else 15_000L
                var expiredAny = false
                val it = discovered.entries.iterator()
                while (it.hasNext()) {
                    val entry = it.next().value
                    // 已保持活跃 TCP 连接的设备不从在线表中过期
                    if (sessions[entry.deviceId]?.alive == true) continue
                    if (now - entry.lastSeenMs >= expireMs) {
                        it.remove()
                        expiredAny = true
                    }
                }
                if (expiredAny) {
                    onDiscoveryUpdated?.invoke()
                    onPeersUpdated?.invoke()
                }

                performHeartbeatCheckAndSend()

                val sleepMs = when {
                    sessions.isNotEmpty() -> 2_000L
                    isScreenOff -> 15_000L
                    else -> 4_000L
                }
                Thread.sleep(sleepMs)
            }
        }
    }

    fun connectToPeer(ip: String, port: Int, pairCode: String, isAutoReconnect: Boolean = false, isFreshPair: Boolean = false) {
        val rawInput = ip.trim()
        if (rawInput.isEmpty()) return
        var cleanIp = rawInput
        var resolvedPort = port
        val colonIdx = rawInput.indexOf(':')
        if (colonIdx > 0) {
            cleanIp = rawInput.substring(0, colonIdx)
            rawInput.substring(colonIdx + 1).toIntOrNull()?.let { if (it in 1..65535) resolvedPort = it }
        }
        if (cleanIp.isEmpty()) return
        if (!isFreshPair && getSavedPeers().none { it.ip == cleanIp }) {
            log("拒绝连接：未在已配对设备列表中找到 $cleanIp")
            return
        }
        val endpointKey = "$cleanIp:$resolvedPort"
        if (!connectingEndpoints.add(endpointKey)) return

        ioPool.execute {
            try {
                if (isAutoReconnect) {
                    log("正在自动重连上次设备 $cleanIp:$resolvedPort ...")
                } else {
                    log("正在连接 $cleanIp:$resolvedPort ...")
                }

                val discMatch = discovered.values.firstOrNull { it.ip == cleanIp }
                if (discMatch != null && discMatch.udpPort != 0 && discMatch.udpPort != Constants.DISCOVERY_UDP_PORT) {
                    sendMfcrReverseConnect(cleanIp, discMatch.udpPort)
                }

                try {
                    val s = Socket()
                    s.connect(InetSocketAddress(cleanIp, resolvedPort), 1800)
                    handleSocket(s, cleanIp, true, pairCode, isFreshPair)
                    return@execute
                } catch (_: Exception) {}

                // 直连被下层路由器防火墙拦截时，补发 MFCR 反向回连请求并等待入站 TCP
                if (discMatch != null && discMatch.udpPort != 0) {
                    sendMfcrReverseConnect(cleanIp, discMatch.udpPort)
                    for (i in 0 until 20) {
                        Thread.sleep(100)
                        if (sessions.values.any { it.alive && it.info.ip == cleanIp }) {
                            return@execute
                        }
                    }
                }

                log(if (isAutoReconnect) "自动重连失败（目标可能离线）" else "连接 $cleanIp:$resolvedPort 失败：无法连接到目标设备")
                onConnectFailed?.invoke()
                onPeersUpdated?.invoke()
            } finally {
                connectingEndpoints.remove(endpointKey)
            }
        }
    }

    fun disconnectPeer(deviceId: String) {
        val prefs = getSharedPreferences("mfiles_peers", Context.MODE_PRIVATE)
        if (prefs.getString("last_active_id", "") == deviceId) {
            prefs.edit().remove("last_active_id").apply()
        }
        val target = sessions.remove(deviceId)
        if (sessions.isEmpty()) {
            cancelHeartbeatAlarm()
        }
        if (target != null) {
            target.localGracefulDisconnect = true
            val prevUdpPort = discovered[deviceId]?.udpPort ?: Constants.DISCOVERY_UDP_PORT
            discovered[deviceId] = DiscoveredDevice(
                deviceId, target.info.name, target.info.ip, target.info.port, System.currentTimeMillis(), prevUdpPort
            )
            triggerHaptic()
            log("已主动断开设备：${target.info.name}")
            ioPool.execute {
                sendEncryptedFrame(target, byteArrayOf(0x09))
                try { Thread.sleep(30) } catch (_: Exception) {}
                closeSession(target)
            }
        }
        onPeersUpdated?.invoke()
        onDiscoveryUpdated?.invoke()
    }

    fun reconnectLastPeerIfNeeded() {
        if (isSuspendedForPower) return
        val now = System.currentTimeMillis()
        for (sess in sessions.values.toList()) {
            if (now - sess.lastRecvMs > Constants.RECV_TIMEOUT_MS) {
                sessions.remove(sess.info.deviceId)
                discovered.remove(sess.info.deviceId)
                closeSession(sess)
                log("设备 ${sess.info.name} 心跳超时，已断开")
                onPeersUpdated?.invoke()
                onDiscoveryUpdated?.invoke()
            }
        }
        val lastId = getSharedPreferences("mfiles_peers", Context.MODE_PRIVATE)
            .getString("last_active_id", "").orEmpty()
        if (lastId.isNotEmpty() && sessions[lastId]?.alive != true) {
            // 如果上次设备当前不在线，则不重试重连以节省资源
            val liveDisc = discovered[lastId]?.takeIf { now - it.lastSeenMs < 15_000L } ?: return
            getSavedPeers().find { it.deviceId == lastId }?.let { target ->
                val targetIp = liveDisc.ip.ifEmpty { target.ip }
                val targetPort = if (liveDisc.port > 0) liveDisc.port else target.port
                connectToPeer(targetIp, targetPort, target.pairCode, isAutoReconnect = true)
            }
        }
    }

    private fun sendDiscoveryBroadcastPacket() {
        try {
            val idBytes = identity.deviceId.toByteArray(Charsets.UTF_8)
            val nameBytes = getDeviceName().toByteArray(Charsets.UTF_8)
            val out = ByteArrayOutputStream().apply {
                write("MFDP".toByteArray(Charsets.UTF_8))
                write((getListenPort() shr 8) and 0xFF)
                write(getListenPort() and 0xFF)
                write(idBytes.size); write(idBytes)
                write(nameBytes.size); write(nameBytes)
                write(0x00)
                appendPairedIdsExtension(this)
            }.toByteArray()
            for (bAddr in getAllBroadcastAddresses()) {
                try {
                    udpSocket?.send(DatagramPacket(out, out.size, bAddr, Constants.DISCOVERY_UDP_PORT))
                } catch (_: Exception) {}
            }
        } catch (_: Exception) {}
    }

    /**
     * 主页顶部下拉刷新，主动扫描一次同层局域网设备并重置后台定时扫描计时器
     */
    fun triggerManualLanScan(onComplete: (() -> Unit)? = null) {
        if (isManualScanning) {
            onComplete?.invoke()
            return
        }
        if (getLocalIpAddresses().isEmpty()) {
            for (sess in sessions.values.toList()) {
                sessions.remove(sess.info.deviceId, sess)
                closeSession(sess)
            }
            discovered.clear()
            onDiscoveryUpdated?.invoke()
            onPeersUpdated?.invoke()
            onComplete?.invoke()
            return
        }

        isManualScanning = true
        val scanStartMs = System.currentTimeMillis()
        lastBroadcastSentMs = scanStartMs
        ioPool.execute {
            try {
                // 1. 向当前活跃 TCP 会话发送即时心跳并发送两轮 UDP 探测包
                for (sess in sessions.values.toList()) {
                    if (sess.alive && !sendEncryptedFrame(sess, byteArrayOf(0x08))) {
                        sessions.remove(sess.info.deviceId, sess)
                        closeSession(sess)
                        log("设备 ${sess.info.name} 连接已断开")
                    }
                }

                sendDiscoveryBroadcastPacket()
                Thread.sleep(180L)
                sendDiscoveryBroadcastPacket()
                Thread.sleep(450L)

                // 2. 移除本次扫描期间未返回任何应答的旧在线设备（同步更新未配对设备与 [在线] 已配对设备）
                val respondedIds = HashSet<String>()
                val it = discovered.entries.iterator()
                while (it.hasNext()) {
                    val entry = it.next().value
                    if (entry.lastSeenMs >= scanStartMs) {
                        respondedIds.add(entry.deviceId)
                    } else {
                        it.remove()
                    }
                }

                // 3. 对未收到 UDP 应答且期间无 TCP 数据包的已连接设备执行快速 TCP 连通性校验
                for (sess in sessions.values.toList()) {
                    if (!sess.alive) continue
                    if (activeSendTaskId != 0L || sess.recvTaskId != 0L) continue
                    if (sess.lastRecvMs >= scanStartMs || respondedIds.contains(sess.info.deviceId)) continue

                    val probePort = if (sess.info.port > 0) sess.info.port else getListenPort()
                    var reachable = false
                    try {
                        Socket().use { probe ->
                            probe.connect(InetSocketAddress(sess.info.ip, probePort), 800)
                            reachable = true
                        }
                    } catch (_: Exception) {
                        reachable = false
                    }
                    if (!reachable) {
                        sessions.remove(sess.info.deviceId, sess)
                        closeSession(sess)
                        log("设备 ${sess.info.name} 已离线")
                    }
                }
            } catch (_: Exception) {
            } finally {
                lastBroadcastSentMs = System.currentTimeMillis()
                isManualScanning = false
                onDiscoveryUpdated?.invoke()
                onPeersUpdated?.invoke()
                onComplete?.invoke()
            }
        }
    }

    private fun closeSession(sess: PeerSession) {
        sess.alive = false
        var hadIncompleteRecv = false
        synchronized(sess.recvLock) {
            hadIncompleteRecv = (sess.recvTaskId != 0L || sess.currentOutStream != null || sess.currentTempUri != null || sess.currentTempFile != null)
            finalizeOrDeleteDownload(sess, commit = false)
            sess.recvTaskId = 0L
        }
        if (hadIncompleteRecv) {
            setTransferWakeLocks(false)
            onProgressUpdated?.invoke(ProgressState(false))
        }
        try { sess.socket.close() } catch (_: Exception) {}
    }

    private fun sendEncryptedFrame(sess: PeerSession, plain: ByteArray): Boolean {
        return try {
            val cipherBlob = CryptoManager.encrypt(plain)
            synchronized(sess.sendLock) {
                if (!sess.alive) return false
                sess.outStream.writeShort(Constants.FRAME_MAGIC)
                sess.outStream.writeInt(cipherBlob.size)
                sess.outStream.write(cipherBlob)
                sess.outStream.flush()
                sess.lastSendMs = System.currentTimeMillis()
            }
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun recvEncryptedFrame(inStream: DataInputStream): ByteArray? {
        return try {
            val magic = inStream.readUnsignedShort()
            val len = inStream.readInt()
            if (magic != Constants.FRAME_MAGIC || len <= 0 || len > Constants.MAX_FRAME_SIZE) return null
            val blob = ByteArray(len)
            inStream.readFully(blob)
            CryptoManager.decrypt(blob)
        } catch (_: Exception) {
            null
        }
    }

    private fun resolveReceivedFilePath(fileName: String): String {
        val dlDir = android.os.Environment.getExternalStoragePublicDirectory(android.os.Environment.DIRECTORY_DOWNLOADS)
        val subFile = java.io.File(java.io.File(dlDir, "MFiles"), fileName)
        if (subFile.exists()) return subFile.absolutePath
        return java.io.File(dlDir, fileName).absolutePath
    }

    private fun handleSocket(s: Socket, remoteIp: String, isOutbound: Boolean, expectedCode: String, isFreshPair: Boolean = false) {
        s.tcpNoDelay = true
        s.keepAlive = true
        s.soTimeout = Constants.RECV_TIMEOUT_MS.toInt()
        val inStream = DataInputStream(BufferedInputStream(s.getInputStream()))
        val tempSess = PeerSession(s, PeerInfo("", "", remoteIp, 0, ""))

        if (isOutbound) {
            val isReconnect = !isFreshPair && getSavedPeers().any { it.ip == remoteIp }
            val idB = identity.deviceId.toByteArray(Charsets.UTF_8)
            val nmB = getDeviceName().toByteArray(Charsets.UTF_8)
            val cdB = expectedCode.toByteArray(Charsets.UTF_8)
            val ownB = identity.pairCode.toByteArray(Charsets.UTF_8)
            val req = ByteArrayOutputStream().apply {
                write(0x01)
                write(idB.size); write(idB)
                write(nmB.size); write(nmB)
                write((getListenPort() shr 8) and 0xFF)
                write(getListenPort() and 0xFF)
                write(cdB.size); write(cdB)
                write(ownB.size); write(ownB)
                write(if (isReconnect) 0x01 else 0x00)
            }.toByteArray()

            if (!sendEncryptedFrame(tempSess, req)) { closeSession(tempSess); return }
            val ack = recvEncryptedFrame(inStream)
            if (ack == null || ack.size < 6 || ack[0] != 0x02.toByte()) {
                log("握手失败：密钥不匹配或协议异常")
                onConnectFailed?.invoke()
                closeSession(tempSess); return
            }
            val status = ack[1].toInt() and 0xFF
            var pos = 2
            val pIdLen = ack[pos++].toInt() and 0xFF
            val pId = String(ack, pos, pIdLen, Charsets.UTF_8); pos += pIdLen
            val pNmLen = ack[pos++].toInt() and 0xFF
            val pNm = String(ack, pos, pNmLen, Charsets.UTF_8); pos += pNmLen
            val pPort = ((ack[pos].toInt() and 0xFF) shl 8) or (ack[pos + 1].toInt() and 0xFF); pos += 2

            if (status == 0x02) {
                closeSession(tempSess)
                invalidateStalePairingFromRemote(pId, pNm)
                return
            }
            if (status != 0x00) {
                log("配对失败：6位配对码错误")
                onConnectFailed?.invoke()
                closeSession(tempSess); return
            }

            var storedCode = expectedCode
            if (storedCode.isEmpty() && pos < ack.size) {
                val ownLen = ack[pos++].toInt() and 0xFF
                if (pos + ownLen <= ack.size) {
                    storedCode = String(ack, pos, ownLen, Charsets.UTF_8)
                }
            }

            clearPeerUnpaired(pId)
            tempSess.info = PeerInfo(pId, pNm, remoteIp, pPort, storedCode, true)
            savePeer(tempSess.info)
        } else {
            val req = recvEncryptedFrame(inStream)
            if (req == null || req.size < 6 || req[0] != 0x01.toByte()) { closeSession(tempSess); return }
            var pos = 1
            val pIdLen = req[pos++].toInt() and 0xFF
            val pId = String(req, pos, pIdLen, Charsets.UTF_8); pos += pIdLen
            val pNmLen = req[pos++].toInt() and 0xFF
            val pNm = String(req, pos, pNmLen, Charsets.UTF_8); pos += pNmLen
            val pPort = ((req[pos].toInt() and 0xFF) shl 8) or (req[pos + 1].toInt() and 0xFF); pos += 2
            val cdLen = req[pos++].toInt() and 0xFF
            val recvCode = String(req, pos, cdLen, Charsets.UTF_8); pos += cdLen
            var peerOwnCode = ""
            if (pos < req.size) {
                val ownLen = req[pos++].toInt() and 0xFF
                if (pos + ownLen <= req.size) {
                    peerOwnCode = String(req, pos, ownLen, Charsets.UTF_8)
                    pos += ownLen
                }
            }
            val peerMode = if (pos < req.size) (req[pos].toInt() and 0xFF) else 0x01

            fun sendAck(st: Int) {
                val idB = identity.deviceId.toByteArray(Charsets.UTF_8)
                val nmB = getDeviceName().toByteArray(Charsets.UTF_8)
                val ownB = identity.pairCode.toByteArray(Charsets.UTF_8)
                val ack = ByteArrayOutputStream().apply {
                    write(0x02)
                    write(st)
                    write(idB.size); write(idB)
                    write(nmB.size); write(nmB)
                    write((getListenPort() shr 8) and 0xFF)
                    write(getListenPort() and 0xFF)
                    write(ownB.size); write(ownB)
                }.toByteArray()
                sendEncryptedFrame(tempSess, ack)
            }

            if (peerMode == 0x02) {
                val saved = getSavedPeers().find { it.deviceId == pId }
                if (saved != null) {
                    sendAck(0x00)
                    val nextPkt = recvEncryptedFrame(inStream)
                    if (nextPkt != null && nextPkt.isNotEmpty() && (nextPkt[0].toInt() and 0xFF) == 0x0A) {
                        removePeerLocally(pId)
                        log("对方已解除配对：$pNm")
                        onPeersUpdated?.invoke()
                        onDiscoveryUpdated?.invoke()
                    }
                } else {
                    sendAck(0x03)
                }
                closeSession(tempSess)
                return
            }

            val wasUnpaired = isPeerUnpaired(pId)
            val saved = getSavedPeers().find { it.deviceId == pId }
            val isPairedLocally = (saved != null) && !wasUnpaired
            val ackStatus = if (peerMode == 0x01) {
                // 重连模式必须双方均保留有有效配对记录，否则拒绝连接并通知对端作废旧配对信息
                if (!isPairedLocally) {
                    if (wasUnpaired) clearPeerUnpaired(pId)
                    0x02
                } else {
                    0x00
                }
            } else {
                // 首次配对模式（peerMode == 0x00）必须核验本机当前 6 位配对码
                if (recvCode != identity.pairCode) {
                    0x01
                } else {
                    if (wasUnpaired) clearPeerUnpaired(pId)
                    0x00
                }
            }

            sendAck(ackStatus)
            if (ackStatus != 0) {
                if (ackStatus == 0x01) {
                    log("拒绝了来自 $remoteIp 的未授权连接（配对码错误）")
                } else if (ackStatus == 0x02) {
                    log("拒绝了来自 $remoteIp 的重连请求（本机无有效配对记录）")
                }
                closeSession(tempSess); return
            }
            val saved = getSavedPeers().find { it.deviceId == pId }
            val storedCode = peerOwnCode.ifEmpty { saved?.pairCode.orEmpty() }
            tempSess.info = PeerInfo(pId, pNm, remoteIp, pPort, storedCode, true)
            savePeer(tempSess.info)
        }

        getSharedPreferences("mfiles_peers", Context.MODE_PRIVATE)
            .edit().putString("last_active_id", tempSess.info.deviceId).apply()

        sessions.put(tempSess.info.deviceId, tempSess)?.let {
            it.superseded = true
            closeSession(it)
        }
        scheduleNextHeartbeatAlarm()
        val prevUdpPort = discovered[tempSess.info.deviceId]?.udpPort ?: Constants.DISCOVERY_UDP_PORT
        discovered[tempSess.info.deviceId] = DiscoveredDevice(
            tempSess.info.deviceId, tempSess.info.name, remoteIp, tempSess.info.port, System.currentTimeMillis(), prevUdpPort
        )
        triggerHaptic()
        log("已连接设备：${tempSess.info.name} ($remoteIp)")
        onPeerConnected?.invoke()
        onPeersUpdated?.invoke()
        onDiscoveryUpdated?.invoke()

        var peerGracefulDisconnect = false
        var peerUnpaired = false
        var curRecvSavedName = ""
        var curRecvFileSize = 0L

        while (running.get() && tempSess.alive) {
            val pkt = recvEncryptedFrame(inStream) ?: break
            val nowMs = System.currentTimeMillis()
            tempSess.lastRecvMs = nowMs
            val curUdpPort = discovered[tempSess.info.deviceId]?.udpPort ?: Constants.DISCOVERY_UDP_PORT
            discovered[tempSess.info.deviceId] = DiscoveredDevice(
                tempSess.info.deviceId, tempSess.info.name, tempSess.info.ip, tempSess.info.port, nowMs, curUdpPort
            )
            if (pkt.isEmpty()) continue
            val bb = ByteBuffer.wrap(pkt)
            when (bb.get().toInt() and 0xFF) {
                0x08 -> {} // Heartbeat
                0x09 -> {
                    peerGracefulDisconnect = true
                    val prefs = getSharedPreferences("mfiles_peers", Context.MODE_PRIVATE)
                    if (prefs.getString("last_active_id", "") == tempSess.info.deviceId) {
                        prefs.edit().remove("last_active_id").apply()
                    }
                    break
                }
                0x0A -> {
                    peerUnpaired = true
                    removePeerLocally(tempSess.info.deviceId)
                    break
                }
                0x03 -> {
                    val len = bb.int
                    val bytes = ByteArray(len).also { bb.get(it) }
                    val text = String(bytes, Charsets.UTF_8)
                    val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                    cm.setPrimaryClip(ClipData.newPlainText("传送门", text))
                    HistoryDatabase.getInstance(this).recordClipboard(
                        direction = HistoryDatabase.DIRECTION_RECEIVE,
                        peerName = tempSess.info.name,
                        peerIp = remoteIp,
                        text = text
                    )
                    triggerHaptic()
                    val charCount = text.codePointCount(0, text.length)
                    log("已接收来自 ${tempSess.info.name} 的剪贴板（$charCount 字符）")
                }
                0x04 -> {
                    synchronized(tempSess.recvLock) {
                        tempSess.abortedRecvTaskId = 0L
                        finalizeOrDeleteDownload(tempSess, commit = false)
                        curRecvSavedName = ""
                        curRecvFileSize = 0L
                        tempSess.recvTaskId = bb.long
                        val fileCount = bb.int
                        tempSess.recvTotalBytes = bb.long
                        tempSess.recvDoneBytes = 0L
                        tempSess.recvFileIndex = -1
                        setTransferWakeLocks(true)
                        log("正在接收 ${tempSess.info.ip} 发送的 $fileCount 个文件 ...")
                    }
                }
                0x05 -> {
                    val taskId = bb.long
                    val fileIdx = bb.int
                    val nameLen = bb.short.toInt() and 0xFFFF
                    val nameBytes = ByteArray(nameLen).also { bb.get(it) }
                    val rawName = String(nameBytes, Charsets.UTF_8).substringAfterLast('/').substringAfterLast('\\')
                    val fileSize = bb.long
                    bb.long // offset
                    val chunk = ByteArray(bb.remaining()).also { bb.get(it) }

                    var updatedPct = -1
                    var curName = ""
                    synchronized(tempSess.recvLock) {
                        if ((taskId != 0L && taskId == tempSess.abortedRecvTaskId) ||
                            tempSess.recvTaskId == 0L || taskId != tempSess.recvTaskId) {
                            return@synchronized
                        }
                        if (fileIdx != tempSess.recvFileIndex || tempSess.currentOutStream == null) {
                            if (tempSess.currentOutStream != null) {
                                finalizeOrDeleteDownload(tempSess, commit = true)
                                if (curRecvSavedName.isNotEmpty()) {
                                    HistoryDatabase.getInstance(this).recordFile(
                                        direction = HistoryDatabase.DIRECTION_RECEIVE,
                                        peerName = tempSess.info.name,
                                        peerIp = remoteIp,
                                        filePath = resolveReceivedFilePath(curRecvSavedName),
                                        byteSize = curRecvFileSize
                                    )
                                }
                            }
                            tempSess.recvFileIndex = fileIdx
                            tempSess.currentSavedName = rawName.ifEmpty { "received_file.bin" }
                            tempSess.currentOutStream = openTempDownloadStream(tempSess, tempSess.currentSavedName)
                            curRecvSavedName = tempSess.currentSavedName
                            curRecvFileSize = fileSize
                        }
                        if (chunk.isNotEmpty()) {
                            tempSess.currentOutStream?.write(chunk)
                        }
                        tempSess.recvDoneBytes += chunk.size
                        updatedPct = if (tempSess.recvTotalBytes > 0) ((tempSess.recvDoneBytes * 100) / tempSess.recvTotalBytes).toInt() else 100
                        curName = tempSess.currentSavedName
                    }
                    if (updatedPct >= 0) {
                        onProgressUpdated?.invoke(ProgressState(true, false, "接收：$curName", updatedPct))
                    }
                }
                0x06 -> {
                    val pktTaskId = if (bb.remaining() >= 8) bb.long else 0L
                    var committed = false
                    var finishedName = ""
                    var finishedSize = 0L
                    synchronized(tempSess.recvLock) {
                        if ((pktTaskId != 0L && pktTaskId == tempSess.abortedRecvTaskId) || tempSess.recvTaskId == 0L) {
                            // 接收端已主动中止，忽略迟到的完成包
                        } else {
                            finalizeOrDeleteDownload(tempSess, commit = true)
                            finishedName = curRecvSavedName
                            finishedSize = curRecvFileSize
                            curRecvSavedName = ""
                            curRecvFileSize = 0L
                            tempSess.recvTaskId = 0L
                            committed = true
                        }
                    }
                    if (committed) {
                        if (finishedName.isNotEmpty()) {
                            HistoryDatabase.getInstance(this).recordFile(
                                direction = HistoryDatabase.DIRECTION_RECEIVE,
                                peerName = tempSess.info.name,
                                peerIp = remoteIp,
                                filePath = resolveReceivedFilePath(finishedName),
                                byteSize = finishedSize
                            )
                        }
                        setTransferWakeLocks(false)
                        onProgressUpdated?.invoke(ProgressState(false, false, "接收完成", 100))
                        triggerHaptic()
                    }
                }
                0x07 -> {
                    val pktTaskId = if (bb.remaining() >= 8) bb.long else 0L
                    val curSendId = activeSendTaskId
                    if (curSendId != 0L && (pktTaskId == curSendId || pktTaskId == 0L)) {
                        abortedSendTargetIds.add(tempSess.info.deviceId)
                        if (abortedSendTargetIds.containsAll(activeSendTargetIds)) {
                            peerAbortedSend = true
                            abortRequested.set(true)
                        } else {
                            log("${tempSess.info.name} 中止了接收")
                        }
                    } else {
                        var shouldNotify = false
                        synchronized(tempSess.recvLock) {
                            if (pktTaskId == 0L || pktTaskId != tempSess.abortedRecvTaskId) {
                                if (pktTaskId != 0L) {
                                    tempSess.abortedRecvTaskId = pktTaskId
                                }
                                finalizeOrDeleteDownload(tempSess, commit = false)
                                curRecvSavedName = ""
                                curRecvFileSize = 0L
                                tempSess.recvTaskId = 0L
                                shouldNotify = true
                            }
                        }
                        if (shouldNotify) {
                            setTransferWakeLocks(false)
                            onProgressUpdated?.invoke(ProgressState(false))
                            log("对方中止了文件传输")
                        }
                    }
                }
            }
        }

        sessions.remove(tempSess.info.deviceId, tempSess)
        if (sessions.isEmpty()) {
            cancelHeartbeatAlarm()
        }
        if (!tempSess.superseded) {
            val isGraceful = (peerGracefulDisconnect || tempSess.localGracefulDisconnect) && !peerUnpaired
            if (isGraceful) {
                val lastUdpPort = discovered[tempSess.info.deviceId]?.udpPort ?: Constants.DISCOVERY_UDP_PORT
                discovered[tempSess.info.deviceId] = DiscoveredDevice(
                    tempSess.info.deviceId, tempSess.info.name, tempSess.info.ip, tempSess.info.port, System.currentTimeMillis(), lastUdpPort
                )
            } else {
                discovered.remove(tempSess.info.deviceId)
            }
            closeSession(tempSess)
            if (!tempSess.localGracefulDisconnect) {
                val discLog = when {
                    peerUnpaired -> "对方已解除配对：${tempSess.info.name}"
                    peerGracefulDisconnect -> "对方已主动断开连接：${tempSess.info.name}"
                    else -> "设备已断开：${tempSess.info.name}"
                }
                log(discLog)
            }
            onPeersUpdated?.invoke()
            onDiscoveryUpdated?.invoke()
        } else {
            closeSession(tempSess)
        }
    }

    private fun cleanupResidualTempFiles() {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val projection = arrayOf(MediaStore.Downloads._ID, MediaStore.Downloads.DISPLAY_NAME)
                val selection = "${MediaStore.Downloads.DISPLAY_NAME} LIKE ? OR ${MediaStore.Downloads.DISPLAY_NAME} LIKE ?"
                val args = arrayOf("%.mfiles_part_tmp", "mfiles_tmp_%.part")
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    val queryArgs = Bundle().apply {
                        putString(ContentResolver.QUERY_ARG_SQL_SELECTION, selection)
                        putStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, args)
                        putInt(MediaStore.QUERY_ARG_MATCH_PENDING, MediaStore.MATCH_INCLUDE)
                    }
                    contentResolver.query(MediaStore.Downloads.EXTERNAL_CONTENT_URI, projection, queryArgs, null)?.use { cursor ->
                        val idCol = cursor.getColumnIndexOrThrow(MediaStore.Downloads._ID)
                        while (cursor.moveToNext()) {
                            val itemUri = ContentUris.withAppendedId(MediaStore.Downloads.EXTERNAL_CONTENT_URI, cursor.getLong(idCol))
                            try { contentResolver.delete(itemUri, null, null) } catch (_: Exception) {}
                        }
                    }
                } else {
                    @Suppress("DEPRECATION")
                    val queryUri = MediaStore.setIncludePending(MediaStore.Downloads.EXTERNAL_CONTENT_URI)
                    contentResolver.query(queryUri, projection, selection, args, null)?.use { cursor ->
                        val idCol = cursor.getColumnIndexOrThrow(MediaStore.Downloads._ID)
                        while (cursor.moveToNext()) {
                            val itemUri = ContentUris.withAppendedId(MediaStore.Downloads.EXTERNAL_CONTENT_URI, cursor.getLong(idCol))
                            try { contentResolver.delete(itemUri, null, null) } catch (_: Exception) {}
                        }
                    }
                }
            }
            @Suppress("DEPRECATION")
            val dir = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), "MFiles")
            if (dir.exists() && dir.isDirectory) {
                dir.listFiles()?.forEach { f ->
                    if (f.isFile && (f.name.endsWith(".mfiles_part_tmp") || (f.name.startsWith("mfiles_tmp_") && f.name.endsWith(".part")))) {
                        try { f.delete() } catch (_: Exception) {}
                    }
                }
            }
        } catch (_: Exception) {}
    }

    private fun buildCandidateFileNames(rawName: String): List<String> {
        val base = rawName.ifEmpty { "received_file.bin" }
        val dot = base.lastIndexOf('.')
        val stem = if (dot > 0) base.substring(0, dot) else base
        val ext = if (dot > 0) base.substring(dot) else ""

        val list = LinkedHashSet<String>()
        list.add(base)
        for (i in 1..15) {
            list.add("$stem ($i)$ext")
        }
        for (i in 1..9) {
            list.add("$i$base")
        }
        list.add("${stem}_${System.currentTimeMillis() % 100000}$ext")
        return list.toList()
    }

    private fun isMediaStoreNameOccupied(displayName: String): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return false
        return try {
            val projection = arrayOf(MediaStore.Downloads._ID)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val queryArgs = Bundle().apply {
                    putString(ContentResolver.QUERY_ARG_SQL_SELECTION, "${MediaStore.Downloads.DISPLAY_NAME} = ?")
                    putStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, arrayOf(displayName))
                    putInt(MediaStore.QUERY_ARG_MATCH_PENDING, MediaStore.MATCH_INCLUDE)
                    putInt(MediaStore.QUERY_ARG_MATCH_TRASHED, MediaStore.MATCH_INCLUDE)
                }
                contentResolver.query(MediaStore.Downloads.EXTERNAL_CONTENT_URI, projection, queryArgs, null)?.use {
                    it.count > 0
                } ?: false
            } else {
                @Suppress("DEPRECATION")
                val uri = MediaStore.setIncludePending(MediaStore.Downloads.EXTERNAL_CONTENT_URI)
                contentResolver.query(
                    uri,
                    projection,
                    "${MediaStore.Downloads.DISPLAY_NAME} = ?",
                    arrayOf(displayName),
                    null
                )?.use { it.count > 0 } ?: false
            }
        } catch (_: Exception) {
            false
        }
    }

    private fun getMimeTypeForFileName(fileName: String): String {
        val ext = fileName.substringAfterLast('.', "").lowercase(java.util.Locale.ROOT)
        return if (ext == "apk") {
            "application/vnd.android.package-archive"
        } else {
            android.webkit.MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "application/octet-stream"
        }
    }

    private fun openTempDownloadStream(sess: PeerSession, finalFileName: String): OutputStream? {
        val candidates: List<String> = buildCandidateFileNames(finalFileName)
        @Suppress("DEPRECATION")
        val downloadDir = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), "MFiles")

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            for (candidate: String in candidates) {
                if (File(downloadDir, candidate).exists() || isMediaStoreNameOccupied(candidate)) {
                    continue
                }
                try {
                    val values = ContentValues().apply {
                        put(MediaStore.Downloads.DISPLAY_NAME, candidate)
                        put(MediaStore.Downloads.MIME_TYPE, getMimeTypeForFileName(candidate))
                        put(MediaStore.Downloads.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/MFiles")
                        put(MediaStore.Downloads.IS_PENDING, 1)
                    }
                    val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values) ?: continue
                    val os = contentResolver.openOutputStream(uri)
                    if (os != null) {
                        var confirmedName = candidate
                        contentResolver.query(uri, arrayOf(MediaStore.Downloads.DISPLAY_NAME), null, null, null)?.use { c ->
                            if (c.moveToFirst()) {
                                val idx = c.getColumnIndex(MediaStore.Downloads.DISPLAY_NAME)
                                if (idx >= 0) confirmedName = c.getString(idx) ?: candidate
                            }
                        }
                        sess.currentTempUri = uri
                        sess.currentTempFile = null
                        sess.currentSavedName = confirmedName
                        return os
                    }
                    try { contentResolver.delete(uri, null, null) } catch (_: Exception) {}
                } catch (_: Exception) {}
            }
        }

        // 兼容 Android 9 及以下，或 MediaStore 不可用时的直接文件写入
        try {
            downloadDir.mkdirs()
            for (candidate: String in candidates) {
                val targetFile = File(downloadDir, candidate)
                if (targetFile.exists()) continue
                try {
                    val fos = FileOutputStream(targetFile)
                    sess.currentTempUri = null
                    sess.currentTempFile = targetFile
                    sess.currentSavedName = targetFile.name
                    return fos
                } catch (_: Exception) {}
            }
        } catch (_: Exception) {}

        log("创建本地下载文件失败（无可用文件名）：$finalFileName")
        return null
    }

    private fun finalizeOrDeleteDownload(sess: PeerSession, commit: Boolean) {
        try { sess.currentOutStream?.flush() } catch (_: Exception) {}
        try { sess.currentOutStream?.close() } catch (_: Exception) {}
        sess.currentOutStream = null

        val uri = sess.currentTempUri
        val file = sess.currentTempFile
        val desiredName = sess.currentSavedName.ifEmpty { "received_file.bin" }
        sess.currentTempUri = null
        sess.currentTempFile = null
        sess.currentSavedName = ""
        sess.recvFileIndex = -1

        if (!commit) {
            if (uri != null) {
                try { contentResolver.delete(uri, null, null) } catch (_: Exception) {}
            }
            if (file != null) {
                try { file.delete() } catch (_: Exception) {}
            }
            return
        }

        if (uri != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            try {
                // 仅解除 IS_PENDING 状态，不再修改 DISPLAY_NAME
                val publishValues = ContentValues().apply {
                    put(MediaStore.Downloads.IS_PENDING, 0)
                }
                val rows = contentResolver.update(uri, publishValues, null, null)
                if (rows > 0) {
                    var actualName = desiredName
                    contentResolver.query(uri, arrayOf(MediaStore.Downloads.DISPLAY_NAME), null, null, null)?.use { c ->
                        if (c.moveToFirst()) {
                            val idx = c.getColumnIndex(MediaStore.Downloads.DISPLAY_NAME)
                            if (idx >= 0) actualName = c.getString(idx) ?: desiredName
                        }
                    }
                    log("文件已保存至系统下载目录 Download/MFiles：$actualName")
                    return
                }
            } catch (_: Exception) {}

            // 若系统在发布阶段阻止原文件名，将已写入的数据转存到新的备用文件名
            @Suppress("DEPRECATION")
            val downloadDir = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), "MFiles")
            val fallbackCandidates: List<String> = buildCandidateFileNames(desiredName).drop(1)
            for (altName: String in fallbackCandidates) {
                if (File(downloadDir, altName).exists() || isMediaStoreNameOccupied(altName)) continue
                try {
                    val altValues = ContentValues().apply {
                        put(MediaStore.Downloads.DISPLAY_NAME, altName)
                        put(MediaStore.Downloads.MIME_TYPE, getMimeTypeForFileName(altName))
                        put(MediaStore.Downloads.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/MFiles")
                        put(MediaStore.Downloads.IS_PENDING, 1)
                    }
                    val altUri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, altValues) ?: continue
                    val copied = contentResolver.openInputStream(uri)?.use { ins ->
                        contentResolver.openOutputStream(altUri)?.use { outs ->
                            ins.copyTo(outs)
                            true
                        } ?: false
                    } ?: false
                    if (copied && contentResolver.update(altUri, ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }, null, null) > 0) {
                        try { contentResolver.delete(uri, null, null) } catch (_: Exception) {}
                        log("文件已保存至系统下载目录 Download/MFiles：$altName")
                        return
                    }
                    try { contentResolver.delete(altUri, null, null) } catch (_: Exception) {}
                } catch (_: Exception) {}
            }

            try { contentResolver.delete(uri, null, null) } catch (_: Exception) {}
            log("文件保存失败（系统拒绝发布）：$desiredName")
        } else if (file != null) {
            if (file.exists() && file.length() >= 0L) {
                MediaScannerConnection.scanFile(this, arrayOf(file.absolutePath), null, null)
                log("文件已保存至系统下载目录 Download/MFiles：${file.name}")
            } else {
                log("文件保存失败：$desiredName")
            }
        } else {
            log("文件保存失败（未创建本地文件）：$desiredName")
        }
    }

    fun sendClipboardToTargets(text: String, targetIds: List<String>) {
        if (text.isEmpty()) return
        ioPool.execute {
            val bytes = text.toByteArray(Charsets.UTF_8)
            val pkt = ByteBuffer.allocate(5 + bytes.size).apply {
                put(0x03)
                putInt(bytes.size)
                put(bytes)
            }.array()
            var anySent = false
            for (id in targetIds) {
                sessions[id]?.let {
                    if (sendEncryptedFrame(it, pkt)) {
                        anySent = true
                        HistoryDatabase.getInstance(this).recordClipboard(
                            direction = HistoryDatabase.DIRECTION_SEND,
                            peerName = it.info.name,
                            peerIp = it.info.ip,
                            text = text
                        )
                        log("已发送剪贴板至 ${it.info.name}")
                    }
                }
            }
            if (anySent) triggerHaptic()
        }
    }

    fun sendFilesToTargets(uris: List<Uri>, targetIds: List<String>) {
        if (uris.isEmpty() || targetIds.isEmpty()) return
        abortRequested.set(false)
        ioPool.execute {
            val targets = targetIds.mapNotNull { sessions[it] }.filter { it.alive }
            if (targets.isEmpty()) return@execute

            setTransferWakeLocks(true)
            var sendFailed = false
            var completedNormally = false
            try {
                data class FileEntry(val uri: Uri, val name: String, val size: Long)
                val entries = uris.map { uri ->
                    var name = "file.bin"
                    var size = 0L
                    if (uri.scheme.equals("file", ignoreCase = true)) {
                        val path = uri.path
                        if (!path.isNullOrEmpty()) {
                            val f = File(path)
                            name = f.name.ifEmpty { name }
                            if (f.exists()) size = f.length()
                        }
                    } else {
                        contentResolver.query(uri, null, null, null, null)?.use { c ->
                            if (c.moveToFirst()) {
                                val ni = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                                val si = c.getColumnIndex(OpenableColumns.SIZE)
                                if (ni >= 0) name = c.getString(ni) ?: name
                                if (si >= 0) size = c.getLong(si)
                            }
                        }
                    }
                    FileEntry(uri, name, size)
                }
                val totalBytes = entries.sumOf { it.size }
                val taskId = System.currentTimeMillis()

                activeSendTaskId = taskId
                activeSendTargetIds.clear()
                activeSendTargetIds.addAll(targets.map { it.info.deviceId })
                abortedSendTargetIds.clear()
                peerAbortedSend = false

                val targetLabel = if (targets.size == 1) targets[0].info.ip else "${targets.size} 台设备"
                log("开始向 $targetLabel 发送 ${entries.size} 个文件")

                val beginPkt = ByteBuffer.allocate(21).apply {
                    put(0x04); putLong(taskId); putInt(entries.size); putLong(totalBytes)
                }.array()
                var anyBeginSent = false
                targets.forEach {
                    if (sendEncryptedFrame(it, beginPkt)) anyBeginSent = true
                }
                if (!anyBeginSent) {
                    sendFailed = true
                    log("发送中断：目标设备已断开连接")
                    return@execute
                }

                var sentBytes = 0L
                val buf = ByteArray(Constants.FILE_CHUNK_SIZE)
                for ((idx, entry) in entries.withIndex()) {
                    if (abortRequested.get() || sendFailed) break
                    val nameBytes = entry.name.toByteArray(Charsets.UTF_8)
                    var offset = 0L
                    var fileOk = true
                    contentResolver.openInputStream(entry.uri)?.use { ins ->
                        while (!abortRequested.get()) {
                            val n = ins.read(buf)
                            val readLen = if (n < 0) 0 else n
                            val pkt = ByteBuffer.allocate(31 + nameBytes.size + readLen).apply {
                                put(0x05)
                                putLong(taskId)
                                putInt(idx)
                                putShort(nameBytes.size.toShort())
                                put(nameBytes)
                                putLong(entry.size)
                                putLong(offset)
                                if (readLen > 0) put(buf, 0, readLen)
                            }.array()
                            var anySent = false
                            targets.forEach {
                                if (!abortedSendTargetIds.contains(it.info.deviceId)) {
                                    if (sendEncryptedFrame(it, pkt)) {
                                        anySent = true
                                    }
                                }
                            }
                            if (!anySent) {
                                fileOk = false
                                sendFailed = true
                                break
                            }
                            offset += readLen
                            sentBytes += readLen
                            val pct = if (totalBytes > 0) ((sentBytes * 100) / totalBytes).toInt() else 100
                            if (!abortRequested.get()) {
                                onProgressUpdated?.invoke(ProgressState(true, true, "发送：${entry.name}", pct))
                            }
                            if (n <= 0) break
                        }
                        if (fileOk && !abortRequested.get() && !sendFailed) {
                            log("已发送文件：${entry.name}")
                            val displayPath = HistoryDatabase.resolveDisplayPath(this@TransferService, entry.uri, entry.name)
                            for (t in targets) {
                                if (!abortedSendTargetIds.contains(t.info.deviceId)) {
                                    HistoryDatabase.getInstance(this@TransferService).recordFile(
                                        direction = HistoryDatabase.DIRECTION_SEND,
                                        peerName = t.info.name,
                                        peerIp = t.info.ip,
                                        filePath = displayPath,
                                        byteSize = entry.size
                                    )
                                }
                            }
                        }
                    } ?: log("无法读取文件（已跳过）：${entry.name}")
                }

                if (!sendFailed) {
                    val endCmd: Byte = if (abortRequested.get()) 0x07 else 0x06
                    val endPkt = ByteBuffer.allocate(9).apply { put(endCmd); putLong(taskId) }.array()
                    targets.forEach { sendEncryptedFrame(it, endPkt) }
                }

                if (!abortRequested.get() && !sendFailed) {
                    completedNormally = true
                    triggerHaptic()
                }
                when {
                    abortRequested.get() -> log(if (peerAbortedSend) "对方中止了文件传输" else "已中止发送")
                    sendFailed -> log("发送中断：目标设备已断开连接")
                    else -> log("文件发送完成（共 ${entries.size} 个）")
                }
            } catch (e: Exception) {
                log("文件发送异常：${e.message}")
            } finally {
                activeSendTaskId = 0L
                activeSendTargetIds.clear()
                abortedSendTargetIds.clear()
                setTransferWakeLocks(false)
                onProgressUpdated?.invoke(
                    if (completedNormally) ProgressState(false, true, "发送完成", 100)
                    else ProgressState(false)
                )
            }
        }
    }

    fun abortTransfer() {
        abortRequested.set(true)

        val abortedRecvs = mutableListOf<Pair<PeerSession, Long>>()
        for (sess in sessions.values) {
            synchronized(sess.recvLock) {
                if (sess.recvTaskId != 0L || sess.currentOutStream != null || sess.currentTempUri != null || sess.currentTempFile != null) {
                    val tid = sess.recvTaskId
                    if (tid != 0L) {
                        sess.abortedRecvTaskId = tid
                    }
                    sess.recvTaskId = 0L
                    finalizeOrDeleteDownload(sess, commit = false)
                    abortedRecvs.add(sess to tid)
                }
            }
        }

        if (abortedRecvs.isNotEmpty()) {
            ioPool.execute {
                for ((sess, tid) in abortedRecvs) {
                    val abortPkt = ByteBuffer.allocate(9).apply {
                        put(0x07)
                        putLong(tid)
                    }.array()
                    sendEncryptedFrame(sess, abortPkt)
                }
            }
            log("已中止文件接收")
        }

        setTransferWakeLocks(false)
        onProgressUpdated?.invoke(ProgressState(false))
    }

    fun getConnectedPeers(): List<PeerInfo> = sessions.values.filter { it.alive }.map { it.info }

    fun getDiscoveredDevices(): List<DiscoveredDevice> {
        val now = System.currentTimeMillis()
        val pairedOrConnectedIds = HashSet<String>()
        getSavedPeers().forEach { pairedOrConnectedIds.add(it.deviceId) }
        sessions.values.filter { it.alive }.forEach { pairedOrConnectedIds.add(it.info.deviceId) }

        return discovered.values
            .filter { now - it.lastSeenMs < 15_000L && !pairedOrConnectedIds.contains(it.deviceId) }
            .sortedBy { it.deviceId }
    }

    private data class RankedLocalIp(
        val ip: String,
        val priority: Int,
        val isHotspot: Boolean
    )

    private fun isTetheringInterfaceName(ifNameLower: String): Boolean {
        return ifNameLower.startsWith("ap") ||
            ifNameLower.startsWith("swlan") ||
            ifNameLower.startsWith("softap") ||
            ifNameLower.startsWith("rndis") ||
            ifNameLower.startsWith("usb") ||
            ifNameLower.startsWith("ncm") ||
            ifNameLower.startsWith("ecm") ||
            ifNameLower.startsWith("p2p") ||
            ifNameLower.startsWith("wigig") ||
            ifNameLower.startsWith("bridge") ||
            ifNameLower == "bt-pan"
    }

    private fun isVpnOrDummyInterface(ifNameLower: String): Boolean {
        return ifNameLower.startsWith("tun") ||
            ifNameLower.startsWith("tap") ||
            ifNameLower.startsWith("utun") ||
            ifNameLower.startsWith("ppp") ||
            ifNameLower.startsWith("wg") ||
            ifNameLower.startsWith("dummy") ||
            ifNameLower.startsWith("sit") ||
            ifNameLower.startsWith("ip6tnl") ||
            ifNameLower.startsWith("rmnet_ims") ||
            ifNameLower.startsWith("v4-rmnet")
    }

    private fun collectRankedLocalIps(): List<RankedLocalIp> {
        val bestByIp = LinkedHashMap<String, RankedLocalIp>()
        val upstreamLanIps = HashSet<String>()
        val upstreamLanIfNames = HashSet<String>()

        fun putCandidate(ip: String, priority: Int, isHotspot: Boolean) {
            val prev = bestByIp[ip]
            if (prev == null || priority < prev.priority) {
                bestByIp[ip] = RankedLocalIp(ip, priority, isHotspot)
            }
        }

        // 1. 从 ConnectivityManager 读取系统确认的上行客户端网络（Wi-Fi STA / 以太网 / 蜂窝数据，天然不包含下游热点）
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? android.net.ConnectivityManager
        if (cm != null) {
            for (net in cm.allNetworks) {
                val caps = cm.getNetworkCapabilities(net) ?: continue
                if (caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_VPN)) continue

                val priority = when {
                    caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) -> 0
                    caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_ETHERNET) -> 1
                    caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_CELLULAR) -> 2
                    else -> continue
                }
                val lp = cm.getLinkProperties(net) ?: continue
                val lpIfName = lp.interfaceName.orEmpty().lowercase(java.util.Locale.ROOT)
                if (priority <= 1 && lpIfName.isNotEmpty()) {
                    upstreamLanIfNames.add(lpIfName)
                }

                for (la in lp.linkAddresses) {
                    val addr = la.address as? Inet4Address ?: continue
                    if (addr.isLoopbackAddress || addr.isLinkLocalAddress) continue
                    val host = addr.hostAddress ?: continue
                    if (priority <= 1) {
                        upstreamLanIps.add(host)
                    }
                    putCandidate(host, priority, isHotspot = false)
                }
            }
        }

        // 2. 补充枚举 NetworkInterface：未在 ConnectivityManager 上行 Wi-Fi/以太网中登记的 wlan*/ap*/swlan* 均为热点 AP
        try {
            NetworkInterface.getNetworkInterfaces()?.toList()?.forEach { nif ->
                if (nif.isLoopback || !nif.isUp) return@forEach
                val ifName = nif.name.orEmpty().lowercase(java.util.Locale.ROOT)
                if (isVpnOrDummyInterface(ifName)) return@forEach

                nif.inetAddresses.toList().filterIsInstance<Inet4Address>().forEach { addr ->
                    if (addr.isLoopbackAddress || addr.isLinkLocalAddress) return@forEach
                    val host = addr.hostAddress ?: return@forEach

                    val isExplicitTethering = isTetheringInterfaceName(ifName)
                    val isUnregisteredSoftAp = ifName.startsWith("wlan") &&
                        !upstreamLanIps.contains(host) &&
                        !upstreamLanIfNames.contains(ifName)

                    val hotspot = isExplicitTethering || isUnregisteredSoftAp
                    val priority = when {
                        hotspot -> 10
                        ifName == "wlan0" || ifName.startsWith("eth") -> 0
                        ifName.startsWith("wlan") -> 1
                        ifName.startsWith("rmnet") || ifName.startsWith("ccmni") ||
                            ifName.startsWith("pdp") || ifName.startsWith("wwan") ||
                            ifName.startsWith("seth_lte") -> 2
                        else -> 3
                    }
                    putCandidate(host, priority, hotspot)
                }
            }
        } catch (_: Exception) {}

        return bestByIp.values.sortedBy { it.priority }
    }

    fun getLocalIpAddresses(): List<String> {
        return collectRankedLocalIps().map { it.ip }
    }

    fun getPrimaryQrIpAddress(): String {
        return collectRankedLocalIps().firstOrNull { !it.isHotspot }?.ip ?: "127.0.0.1"
    }

    fun getSavedPeers(): List<PeerInfo> {
        val now = System.currentTimeMillis()
        val prefs = getSharedPreferences("mfiles_peers", Context.MODE_PRIVATE)
        val raw = prefs.getString("list", "[]") ?: "[]"
        val arr = JSONArray(raw)
        val out = mutableListOf<PeerInfo>()
        for (i in 0 until arr.length()) {
            val o = arr.getJSONObject(i)
            val id = o.getString("id")
            val activeSess = sessions[id]?.takeIf { it.alive }
            val lanDisc = discovered[id]?.takeIf { now - it.lastSeenMs < 15_000L }
            val isConn = activeSess != null
            val isOnline = isConn || (lanDisc != null)
            val ip = activeSess?.info?.ip ?: lanDisc?.ip ?: o.getString("ip")
            val name = activeSess?.info?.name ?: lanDisc?.name ?: o.getString("name")
            out.add(PeerInfo(id, name, ip, o.getInt("port"), o.getString("code"), isConn, isOnline))
        }
        return out
    }

    private fun savePeer(peer: PeerInfo) {
        val oldList = getSavedPeers()
        val keptCode = peer.pairCode.ifEmpty {
            oldList.find { it.deviceId == peer.deviceId }?.pairCode.orEmpty()
        }
        val merged = peer.copy(pairCode = keptCode)
        val newList = oldList.filter { it.deviceId != peer.deviceId }.toMutableList()
        // 最近连接的设备插入首位
        newList.add(0, merged)
        while (newList.size > Constants.MAX_SAVED_PEERS) {
            newList.removeAt(newList.lastIndex)
        }
        val arr = JSONArray()
        newList.forEach {
            arr.put(JSONObject().apply {
                put("id", it.deviceId); put("name", it.name); put("ip", it.ip); put("port", it.port); put("code", it.pairCode)
            })
        }
        getSharedPreferences("mfiles_peers", Context.MODE_PRIVATE).edit().putString("list", arr.toString()).apply()
    }

    private fun removePeerLocally(deviceId: String) {
        val prefs = getSharedPreferences("mfiles_peers", Context.MODE_PRIVATE)
        if (prefs.getString("last_active_id", "") == deviceId) {
            prefs.edit().remove("last_active_id").apply()
        }
        val list = getSavedPeers().filter { it.deviceId != deviceId }
        val arr = JSONArray()
        list.forEach {
            arr.put(JSONObject().apply {
                put("id", it.deviceId); put("name", it.name); put("ip", it.ip); put("port", it.port); put("code", it.pairCode)
            })
        }
        prefs.edit().putString("list", arr.toString()).apply()
    }

    private fun isPeerUnpaired(deviceId: String): Boolean {
        val set = getSharedPreferences("mfiles_peers", Context.MODE_PRIVATE)
            .getStringSet("unpaired_ids", emptySet()).orEmpty()
        return set.contains(deviceId)
    }

    private fun markPeerUnpaired(deviceId: String) {
        if (deviceId.isEmpty()) return
        val prefs = getSharedPreferences("mfiles_peers", Context.MODE_PRIVATE)
        val set = HashSet(prefs.getStringSet("unpaired_ids", emptySet()).orEmpty())
        set.add(deviceId)
        prefs.edit().putStringSet("unpaired_ids", set).apply()
    }

    private fun clearPeerUnpaired(deviceId: String) {
        val prefs = getSharedPreferences("mfiles_peers", Context.MODE_PRIVATE)
        val old = prefs.getStringSet("unpaired_ids", emptySet()).orEmpty()
        if (old.contains(deviceId)) {
            val set = HashSet(old)
            set.remove(deviceId)
            prefs.edit().putStringSet("unpaired_ids", set).apply()
        }
    }

    fun forgetPeer(deviceId: String) {
        markPeerUnpaired(deviceId)
        val savedCopy = getSavedPeers().find { it.deviceId == deviceId }
        removePeerLocally(deviceId)
        val activeSess = sessions.remove(deviceId)
        if (sessions.isEmpty()) {
            cancelHeartbeatAlarm()
        }

        if (activeSess != null) {
            ioPool.execute {
                sendEncryptedFrame(activeSess, byteArrayOf(0x0A))
                try { Thread.sleep(30) } catch (_: Exception) {}
                closeSession(activeSess)
                log("已解除与 ${activeSess.info.name} 的配对")
            }
        } else if (savedCopy != null && savedCopy.ip.isNotEmpty()) {
            ioPool.execute {
                try {
                    val s = Socket()
                    val port = if (savedCopy.port > 0) savedCopy.port else getListenPort()
                    s.connect(InetSocketAddress(savedCopy.ip, port), 1500)
                    val inStm = DataInputStream(BufferedInputStream(s.getInputStream()))
                    val tmp = PeerSession(s, savedCopy)
                    val idB = identity.deviceId.toByteArray(Charsets.UTF_8)
                    val nmB = getDeviceName().toByteArray(Charsets.UTF_8)
                    val cdB = savedCopy.pairCode.toByteArray(Charsets.UTF_8)
                    val ownB = identity.pairCode.toByteArray(Charsets.UTF_8)
                    val req = ByteArrayOutputStream().apply {
                        write(0x01)
                        write(idB.size); write(idB)
                        write(nmB.size); write(nmB)
                        write((getListenPort() shr 8) and 0xFF)
                        write(getListenPort() and 0xFF)
                        write(cdB.size); write(cdB)
                        write(ownB.size); write(ownB)
                    }.toByteArray()
                    if (sendEncryptedFrame(tmp, req) && recvEncryptedFrame(inStm) != null) {
                        sendEncryptedFrame(tmp, byteArrayOf(0x0A))
                        try { Thread.sleep(30) } catch (_: Exception) {}
                    }
                    closeSession(tmp)
                } catch (_: Exception) {}
                log("已删除配对记录：${savedCopy.name}")
            }
        }
        onPeersUpdated?.invoke()
        onDiscoveryUpdated?.invoke()
    }

    fun movePeerUp(deviceId: String) {
        val prefs = getSharedPreferences("mfiles_peers", Context.MODE_PRIVATE)
        val raw = prefs.getString("list", "[]") ?: "[]"
        val arr = JSONArray(raw)
        var targetIdx = -1
        for (i in 0 until arr.length()) {
            if (arr.getJSONObject(i).optString("id") == deviceId) {
                targetIdx = i
                break
            }
        }
        if (targetIdx <= 0) return

        val currObj = arr.getJSONObject(targetIdx)
        val prevObj = arr.getJSONObject(targetIdx - 1)
        val newArr = JSONArray()
        for (i in 0 until arr.length()) {
            when (i) {
                targetIdx - 1 -> newArr.put(currObj)
                targetIdx -> newArr.put(prevObj)
                else -> newArr.put(arr.getJSONObject(i))
            }
        }
        prefs.edit().putString("list", newArr.toString()).apply()
        onPeersUpdated?.invoke()
    }

    fun movePeerDown(deviceId: String) {
        val prefs = getSharedPreferences("mfiles_peers", Context.MODE_PRIVATE)
        val raw = prefs.getString("list", "[]") ?: "[]"
        val arr = JSONArray(raw)
        var targetIdx = -1
        for (i in 0 until arr.length()) {
            if (arr.getJSONObject(i).optString("id") == deviceId) {
                targetIdx = i
                break
            }
        }
        if (targetIdx < 0 || targetIdx >= arr.length() - 1) return

        val currObj = arr.getJSONObject(targetIdx)
        val nextObj = arr.getJSONObject(targetIdx + 1)
        val newArr = JSONArray()
        for (i in 0 until arr.length()) {
            when (i) {
                targetIdx -> newArr.put(nextObj)
                targetIdx + 1 -> newArr.put(currObj)
                else -> newArr.put(arr.getJSONObject(i))
            }
        }
        prefs.edit().putString("list", newArr.toString()).apply()
        onPeersUpdated?.invoke()
    }
}
