package com.mfiles.transfer

import android.Manifest
import android.app.AlertDialog
import android.content.*
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Rect
import android.net.Uri
import android.os.*
import android.text.InputType
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.view.inputmethod.InputMethodManager
import android.widget.*
import androidx.activity.ComponentActivity
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import java.text.SimpleDateFormat
import java.util.*

class MainActivity : ComponentActivity() {
    private var service: TransferService? = null
    private var bound = false

    private lateinit var tvHeader: TextView
    private lateinit var cbKeepScreenOn: CheckBox
    private lateinit var etIp: EditText
    private lateinit var etCode: EditText
    private lateinit var btnConnect: Button
    private lateinit var peersContainer: LinearLayout
    private lateinit var discoveredContainer: LinearLayout
    private lateinit var progressLayout: LinearLayout
    private lateinit var tvProgress: TextView
    private lateinit var progressBar: ProgressBar
    private lateinit var tvLogs: TextView
    private lateinit var logScroll: ScrollView

    private val logLines = ArrayDeque<String>()

    private val filePicker = registerForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris: List<Uri> ->
        if (uris.isNotEmpty()) {
            dispatchWithTargetPicker(
                onSingleOrConfirmed = { targetIds -> service?.sendFilesToTargets(uris, targetIds) }
            )
        }
    }

    private val conn = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
            service = (binder as TransferService.LocalBinder).getService()
            bound = true
            bindCallbacks()
            refreshAll()
            service?.reconnectLastPeerIfNeeded()
        }
        override fun onServiceDisconnected(name: ComponentName?) {
            bound = false
            service = null
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
        }

        buildUI()
        val intent = Intent(this, TransferService::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(intent) else startService(intent)
        bindService(intent, conn, Context.BIND_AUTO_CREATE)
    }

    override fun onResume() {
        super.onResume()
        service?.reconnectLastPeerIfNeeded()
    }

    override fun onDestroy() {
        if (bound) unbindService(conn)
        super.onDestroy()
    }

    // 点击任意非输入框区域时自动收起键盘
    override fun dispatchTouchEvent(ev: MotionEvent): Boolean {
        if (ev.action == MotionEvent.ACTION_DOWN) {
            val v = currentFocus
            if (v is EditText) {
                val outRect = Rect()
                v.getGlobalVisibleRect(outRect)
                if (!outRect.contains(ev.rawX.toInt(), ev.rawY.toInt())) {
                    v.clearFocus()
                    val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
                    imm.hideSoftInputFromWindow(v.windowToken, 0)
                }
            }
        }
        return super.dispatchTouchEvent(ev)
    }

    private fun isNightMode(): Boolean {
        return (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES
    }

    private fun buildUI() {
        val night = isNightMode()
        val cardBgColor = if (night) 0xFF1C1C1E.toInt() else 0xFFF2F2F7.toInt()
        val secondaryTextColor = if (night) 0xFFAEAEB2.toInt() else 0xFF6E6E73.toInt()

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(32, 32, 32, 32)
        }

        // 顶部卡片：左侧本机信息 + 右侧“保持屏幕常亮”复选框
        val topCard = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(24, 18, 20, 18)
            setBackgroundColor(cardBgColor)
        }
        tvHeader = TextView(this).apply {
            textSize = 15f
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        cbKeepScreenOn = CheckBox(this).apply {
            text = "保持屏幕常亮"
            textSize = 13f
            isChecked = false
            setOnCheckedChangeListener { _, isChecked ->
                if (isChecked) {
                    window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                } else {
                    window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                }
            }
        }
        topCard.addView(tvHeader)
        topCard.addView(cbKeepScreenOn)
        root.addView(topCard)

        // 手动连接区（移除端口框，加宽 IP 地址输入框与 6 位配对码框）
        val inputRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(0, 16, 0, 8)
        }
        etIp = EditText(this).apply {
            hint = "目标 IP 地址"
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 2.2f)
        }
        etCode = EditText(this).apply {
            hint = "6位配对码"
            inputType = InputType.TYPE_CLASS_NUMBER
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1.35f)
        }
        btnConnect = Button(this).apply {
            text = "连接"
            setOnClickListener {
                val ip = etIp.text.toString().trim()
                val code = etCode.text.toString().trim()
                if (ip.isNotEmpty() && code.isNotEmpty()) {
                    service?.connectToPeer(ip, Constants.DEFAULT_PORT, code)
                } else {
                    appendLog("请填写目标 IP 和 6 位配对码")
                }
            }
        }
        inputRow.addView(etIp); inputRow.addView(etCode); inputRow.addView(btnConnect)
        root.addView(inputRow)

        // 发送按钮区
        val actionRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(0, 8, 0, 12)
        }
        val btnSendFiles = Button(this).apply {
            text = "传送文件"
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            setOnClickListener { filePicker.launch(arrayOf("*/*")) }
        }
        val btnSendClip = Button(this).apply {
            text = "传送剪贴板"
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            setOnClickListener {
                val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                val text = cm.primaryClip?.getItemAt(0)?.coerceToText(this@MainActivity)?.toString().orEmpty()
                if (text.isEmpty()) {
                    appendLog("当前剪贴板无文本内容")
                } else {
                    dispatchWithTargetPicker { targetIds -> service?.sendClipboardToTargets(text, targetIds) }
                }
            }
        }
        actionRow.addView(btnSendFiles); actionRow.addView(btnSendClip)
        root.addView(actionRow)

        // 进度条区域（支持中止）
        progressLayout = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            visibility = View.GONE
            setPadding(0, 4, 0, 12)
        }
        tvProgress = TextView(this)
        progressBar = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply { max = 100 }
        val btnAbort = Button(this).apply {
            text = "中止传送"
            setOnClickListener { service?.abortTransfer() }
        }
        progressLayout.addView(tvProgress); progressLayout.addView(progressBar); progressLayout.addView(btnAbort)
        root.addView(progressLayout)

        // 局域网未配对设备列表
        root.addView(TextView(this).apply {
            text = "同层局域网设备（点击填入）："
            textSize = 13f
            setTextColor(secondaryTextColor)
        })
        discoveredContainer = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(0, 4, 0, 4)
        }
        root.addView(discoveredContainer)

        // 已配对与在线设备列表
        root.addView(TextView(this).apply {
            text = "已配对 / 在线设备（最近连接排在首位）："
            textSize = 13f
            setTextColor(secondaryTextColor)
            setPadding(0, 10, 0, 4)
        })
        peersContainer = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        root.addView(peersContainer)

        // 底部常驻日志框（最新日志显示在第 1 行）
        root.addView(TextView(this).apply {
            text = "运行与接收日志（最新在首行）："
            textSize = 13f
            setTextColor(secondaryTextColor)
            setPadding(0, 10, 0, 4)
        })
        tvLogs = TextView(this).apply { textSize = 12f }
        logScroll = ScrollView(this).apply {
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f)
            setBackgroundColor(cardBgColor)
            setPadding(16, 16, 16, 16)
            addView(tvLogs)
        }
        root.addView(logScroll)
        setContentView(root)
    }

    private fun bindCallbacks() {
        val svc = service ?: return
        svc.onPeersUpdated = { runOnUiThread { refreshAll() } }
        svc.onDiscoveryUpdated = { runOnUiThread { refreshAll() } }
        svc.onProgressUpdated = { state ->
            runOnUiThread {
                progressLayout.visibility = if (state.active) View.VISIBLE else View.GONE
                tvProgress.text = "${state.label} (${state.percent}%)"
                progressBar.progress = state.percent
            }
        }
        svc.onLog = { msg -> runOnUiThread { appendLog(msg) } }
    }

    private fun appendLog(msg: String) {
        val ts = SimpleDateFormat("HH:mm:ss", Locale.getDefault()).format(Date())
        logLines.addFirst("[$ts] $msg")
        while (logLines.size > 200) logLines.removeLast()
        tvLogs.text = logLines.joinToString("\n")
        logScroll.post { logScroll.scrollTo(0, 0) }
    }

    private fun refreshAll() {
        val svc = service ?: return
        val ips = svc.getLocalIpAddresses().joinToString(" / ").ifEmpty { "未连接 Wi-Fi" }
        tvHeader.text = "本机 IP：$ips\n本机固定配对码：【 ${svc.identity.pairCode} 】"

        val savedPeers = svc.getSavedPeers()
        val activePeer = savedPeers.firstOrNull { it.connected }
        val locked = (activePeer != null)
        if (activePeer != null) {
            etIp.setText(activePeer.ip)
            if (activePeer.pairCode.isNotEmpty()) {
                etCode.setText(activePeer.pairCode)
            }
        }
        etIp.isEnabled = !locked
        etCode.isEnabled = !locked
        btnConnect.isEnabled = !locked

        refreshDiscovered()

        peersContainer.removeAllViews()
        if (savedPeers.isEmpty()) {
            peersContainer.addView(TextView(this).apply {
                text = "暂无已配对设备"
                textSize = 12f
                alpha = 0.65f
                setPadding(8, 8, 8, 8)
            })
        } else {
            for (p in savedPeers) {
                val statusTag = when {
                    p.connected -> "[已连接]"
                    p.onlineInLan -> "[在线]"
                    else -> "[离线]"
                }
                val row = LinearLayout(this).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                }
                val label = TextView(this).apply {
                    text = "$statusTag ${p.name}\n(${p.ip})"
                    maxLines = 2
                    ellipsize = android.text.TextUtils.TruncateAt.END
                    layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                }
                val btnToggle = Button(this).apply {
                    text = if (p.connected) "断开" else "连接"
                    setOnClickListener {
                        if (p.connected) svc.disconnectPeer(p.deviceId)
                        else svc.connectToPeer(p.ip, if (p.port > 0) p.port else Constants.DEFAULT_PORT, p.pairCode)
                    }
                }
                val btnDel = Button(this).apply {
                    text = "删除"
                    setOnClickListener {
                        AlertDialog.Builder(this@MainActivity)
                            .setTitle("确认删除配对")
                            .setMessage("确定要删除已配对设备“${p.name}”吗？删除后下次连接需要重新输入6位配对码。")
                            .setPositiveButton("删除") { _, _ -> svc.forgetPeer(p.deviceId) }
                            .setNegativeButton("取消", null)
                            .show()
                    }
                }
                row.addView(label); row.addView(btnToggle); row.addView(btnDel)
                peersContainer.addView(row)
            }
        }
    }

    private fun refreshDiscovered() {
        val svc = service ?: return
        discoveredContainer.removeAllViews()
        val list = svc.getDiscoveredDevices()
        if (list.isEmpty()) {
            discoveredContainer.addView(TextView(this).apply {
                text = "暂无未配对设备（跨路由请直接在上方输入 IP）"
                textSize = 12f
                alpha = 0.65f
                setPadding(8, 8, 8, 8)
            })
            return
        }
        val locked = svc.getConnectedPeers().isNotEmpty()
        for (d in list) {
            val btn = Button(this).apply {
                text = "${d.name} (${d.ip})"
                setOnClickListener {
                    if (locked) return@setOnClickListener
                    etIp.setText(d.ip)
                }
            }
            discoveredContainer.addView(btn)
        }
    }

    private fun dispatchWithTargetPicker(onSingleOrConfirmed: (List<String>) -> Unit) {
        val peers = service?.getConnectedPeers().orEmpty()
        if (peers.isEmpty()) {
            appendLog("当前无已连接设备，请先配对连接")
            return
        }
        if (peers.size == 1) {
            onSingleOrConfirmed(listOf(peers[0].deviceId))
            return
        }
        val names = peers.map { "${it.name} (${it.ip})" }.toTypedArray()
        val checked = BooleanArray(peers.size) { true }
        AlertDialog.Builder(this)
            .setTitle("选择要发送的设备（当前连接 ${peers.size} 台）")
            .setMultiChoiceItems(names, checked) { _, which, isChecked -> checked[which] = isChecked }
            .setPositiveButton("确认发送") { _, _ ->
                val selected = peers.filterIndexed { idx, _ -> checked[idx] }.map { it.deviceId }
                if (selected.isNotEmpty()) onSingleOrConfirmed(selected)
            }
            .setNegativeButton("取消", null)
            .show()
    }
}
