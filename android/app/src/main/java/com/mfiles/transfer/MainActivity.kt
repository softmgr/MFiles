package com.mfiles.transfer

import android.Manifest
import android.animation.ValueAnimator
import android.annotation.SuppressLint
import android.app.Activity
import android.app.AlertDialog
import android.app.Dialog
import android.content.*
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.*
import android.hardware.camera2.*
import android.media.ImageReader
import android.net.Uri
import android.os.*
import android.provider.MediaStore
import android.text.InputFilter
import android.text.InputType
import android.text.TextUtils
import android.view.*
import android.view.animation.DecelerateInterpolator
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.*
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import java.io.File
import java.text.SimpleDateFormat
import java.util.*
import java.util.concurrent.atomic.AtomicBoolean

class MainActivity : ComponentActivity() {
    private var service: TransferService? = null
    private var bound = false

    private lateinit var ivQrCode: ImageView
    private lateinit var etDeviceName: EditText
    private lateinit var tvLocalIp: TextView
    private lateinit var tvPairCode: TextView
    private lateinit var btnScan: ImageButton
    private var keepScreenOn = false
    private var isTransferringActive = false
    private var reopenScannerOnGalleryCancel = false
    private var scannerHadCamera = false
    private lateinit var etIp: EditText
    private lateinit var etCode: EditText
    private lateinit var btnConnect: Button
    private lateinit var peersContainer: LinearLayout
    private lateinit var discoveredContainer: LinearLayout
    private lateinit var progressLayout: LinearLayout
    private lateinit var tvProgress: TextView
    private lateinit var progressBar: ProgressBar
    private lateinit var btnAbortTransfer: Button
    private lateinit var tvLogs: TextView
    private lateinit var mainScroll: ScrollView

    // 4 页面与悬浮液态玻璃底部导航栏
    private var currentTab = 0
    private lateinit var pagePager: PageSwipeContainer
    private lateinit var floatingNavBar: NavBarSwipeLayout
    private val navTabViews = mutableListOf<NavTabSlot>()
    private lateinit var etListenPort: EditText
    private lateinit var tvPortStatus: TextView
    private lateinit var btnSavePort: Button
    private var touchDownX = 0f
    private var touchDownY = 0f

    // 传输历史页面控件与状态
    private var historyCategory = HistoryDatabase.CATEGORY_FILE
    private lateinit var btnTabFileHistory: TextView
    private lateinit var btnTabClipHistory: TextView
    private lateinit var etHistorySearch: EditText
    private lateinit var btnClearHistorySearch: TextView
    private lateinit var historyListContainer: LinearLayout
    private lateinit var historyScroll: ScrollView
    private lateinit var tvHistoryToast: TextView
    private val historyHandler = Handler(Looper.getMainLooper())
    private var historySearchRunnable: Runnable? = null
    private var historyToastRunnable: Runnable? = null
    private var allCategoryHistoryRecords: List<TransferHistoryRecord> = emptyList()

    // 文件管理页面控件与状态
    private var fmIsTrashMode = false
    private var fmSortCol = FileManagerRepository.SORT_COL_NONE
    private var fmSortOrder = FileManagerRepository.SORT_ORDER_NONE
    private lateinit var fmCurrentDir: File
    private var fmMultiSelect = false
    private val fmSelectedKeys = LinkedHashSet<String>()
    private var fmActionSingleFile: ManagedFileItem? = null
    private var fmActionSingleTrash: TrashFileItem? = null
    private var fmAllFiles: List<ManagedFileItem> = emptyList()
    private var fmAllTrash: List<TrashFileItem> = emptyList()

    private lateinit var filesPageRoot: FrameLayout
    private lateinit var fmPermissionBanner: LinearLayout
    private lateinit var btnFmTabFiles: TextView
    private lateinit var btnFmTabTrash: TextView
    private lateinit var btnEmptyTrashTop: Button
    private lateinit var etFmSearch: EditText
    private lateinit var btnClearFmSearch: TextView
    private lateinit var tvSortName: TextView
    private lateinit var tvSortDate: TextView
    private lateinit var tvSortSize: TextView
    private lateinit var fmScroll: ScrollView
    private lateinit var fmListContainer: LinearLayout
    private lateinit var fmBottomBar: LinearLayout
    private lateinit var tvFmToast: TextView
    private var fmSearchRunnable: Runnable? = null
    private var fmToastRunnable: Runnable? = null
    private var fmRenderRunnable: Runnable? = null
    private var fmLoadGeneration = 0
    private val fmIconCache = HashMap<String, android.graphics.drawable.Drawable>()
    private val fmDirCache = object : LinkedHashMap<String, List<ManagedFileItem>>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, List<ManagedFileItem>>?): Boolean {
            return size > 16
        }
    }

    private var refreshBgSwitchState: (() -> Unit)? = null
    private var isTempFillOverride = false
    private var savedLockedIp = ""
    private var savedLockedCode = ""
    private var progressHideToken = 0
    private val logLines = ArrayDeque<String>()
    private var cachedQrBitmap: Bitmap? = null
    private var cachedQrKey: String = ""
    private var lastDisplayedIpJoined: String = ""

    private var activeScannerDialog: Dialog? = null
    private var activeZoomQrDialog: Dialog? = null
    private var swipedOpenPeerId: String? = null
    // 0 = 关闭, -1 = 左滑展开(删除), 1 = 右滑展开(上移/下移)
    private var swipedOpenSide: Int = 0
    private var lastSameTabTapIndex: Int = -1
    private var lastSameTabTapMs: Long = 0L
    private lateinit var homeRefreshHeader: LinearLayout
    private lateinit var tvHomeRefreshStatus: TextView

    private var openSwipeLayout: SwipeRevealLayout? = null
    private var isSwipingPeerRow = false
    private var pendingRefreshAfterSwipe = false
    private var isMainScrollDragging = false
    private var pendingRefreshAfterScroll = false
    private var lastRenderedPeers: List<PeerInfo>? = null
    private var lastRenderedDiscovered: List<DiscoveredDevice>? = null
    private var lastRenderedNightMode: Boolean? = null
    private var torchEnabled = false
    private var activeCameraDevice: CameraDevice? = null
    private var activeCaptureSession: CameraCaptureSession? = null
    private var activeImageReader: ImageReader? = null
    private var cameraThread: HandlerThread? = null

    private data class NavTabSlot(
        val container: LinearLayout,
        val pillBg: android.graphics.drawable.GradientDrawable,
        val iconView: ImageView,
        val labelView: TextView,
        val index: Int
    )

    private val filePicker = registerForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris: List<Uri> ->
        if (uris.isNotEmpty()) {
            dispatchWithTargetPicker(
                onSingleOrConfirmed = { targetIds -> service?.sendFilesToTargets(uris, targetIds) }
            )
        }
    }

    // 直接调用系统相册 App（MediaStore Images）选图；若未选择或未识别到二维码则返回扫码界面
    private val galleryPickerLauncher = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { res ->
        val shouldReopen = reopenScannerOnGalleryCancel
        reopenScannerOnGalleryCancel = false

        if (res.resultCode != Activity.RESULT_OK || res.data?.data == null) {
            if (shouldReopen) {
                showQrScannerDialog(withCamera = scannerHadCamera)
            }
            return@registerForActivityResult
        }

        val uri = res.data?.data!!
        try {
            val bmp = contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it) }
            if (bmp != null) {
                val raw = QrCodeHelper.decodeFromBitmap(bmp)
                if (raw != null) {
                    handleScannedQrText(raw)
                    return@registerForActivityResult
                } else {
                    appendLog("所选图片中未检测到有效二维码")
                    if (shouldReopen) {
                        showQrScannerDialog(withCamera = scannerHadCamera, initialHint = "所选图片中未检测到有效二维码，请重新扫码或选图")
                    }
                    return@registerForActivityResult
                }
            }
        } catch (e: Exception) {
            appendLog("读取相册图片失败：${e.message}")
        }

        if (shouldReopen) {
            showQrScannerDialog(withCamera = scannerHadCamera)
        }
    }

    private val cameraPermissionLauncher = registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) {
            showQrScannerDialog(withCamera = true)
        } else {
            appendLog("未授予相机权限，已切换为相册选图扫码")
            showQrScannerDialog(withCamera = false)
        }
    }

    private val bgRefreshRunnable = Runnable {
        refreshBgSwitchState?.invoke()
    }

    private val powerWhitelistReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            refreshBgSwitchState?.invoke()
        }
    }
    private var isPowerReceiverRegistered = false

    private fun scheduleBgSwitchRefresh() {
        refreshBgSwitchState?.invoke()
        historyHandler.removeCallbacks(bgRefreshRunnable)
        val delays = longArrayOf(100L, 300L, 600L, 1000L, 1500L, 2200L)
        for (d in delays) {
            historyHandler.postDelayed(bgRefreshRunnable, d)
        }
    }

    private val batteryOptLauncher = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        scheduleBgSwitchRefresh()
    }

    private fun updateKeepScreenOnFlag() {
        if (keepScreenOn || isTransferringActive) {
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
    }

    private val conn = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
            service = (binder as TransferService.LocalBinder).getService()
            bound = true
            bindCallbacks()
            syncLogsFromService()
            if (::etListenPort.isInitialized) {
                etListenPort.setText((service?.getListenPort() ?: Constants.DEFAULT_PORT).toString())
            }
            refreshAll()
            service?.reconnectLastPeerIfNeeded()
        }
        override fun onServiceDisconnected(name: ComponentName?) {
            bound = false
            service = null
            isTransferringActive = false
            updateKeepScreenOnFlag()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_PAN)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
        }

        if (Build.VERSION.SDK_INT <= Build.VERSION_CODES.P) {
            val needPerms = mutableListOf<String>()
            if (ContextCompat.checkSelfPermission(this, Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED) {
                needPerms.add(Manifest.permission.WRITE_EXTERNAL_STORAGE)
            }
            if (ContextCompat.checkSelfPermission(this, Manifest.permission.READ_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED) {
                needPerms.add(Manifest.permission.READ_EXTERNAL_STORAGE)
            }
            if (needPerms.isNotEmpty()) {
                requestPermissions(needPerms.toTypedArray(), 2)
            }
        }

        val prefs = getSharedPreferences("mfiles_prefs", Context.MODE_PRIVATE)
        keepScreenOn = prefs.getBoolean("keep_screen_on", false)
        updateKeepScreenOnFlag()

        val savedHistCat = prefs.getInt("history_selected_category", HistoryDatabase.CATEGORY_FILE)
        historyCategory = if (savedHistCat == HistoryDatabase.CATEGORY_CLIPBOARD) {
            HistoryDatabase.CATEGORY_CLIPBOARD
        } else {
            HistoryDatabase.CATEGORY_FILE
        }

        fmIsTrashMode = prefs.getBoolean("fm_is_trash_mode", false)
        fmSortCol = prefs.getInt("fm_sort_col", FileManagerRepository.SORT_COL_NONE)
        fmSortOrder = prefs.getInt("fm_sort_order", FileManagerRepository.SORT_ORDER_NONE)
        fmCurrentDir = FileManagerRepository.getRootDir(this)

        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() {
                if (currentTab == 1 && ::fmCurrentDir.isInitialized) {
                    if (fmMultiSelect) {
                        exitFmMultiSelect()
                        return
                    }
                    if (fmActionSingleFile != null || fmActionSingleTrash != null) {
                        hideFmActionBar()
                        return
                    }
                    if (!fmIsTrashMode) {
                        val root = FileManagerRepository.getRootDir(this@MainActivity)
                        if (fmCurrentDir.canonicalPath != root.canonicalPath) {
                            fmCurrentDir.parentFile?.let {
                                navigateToFmDirectory(it)
                                return
                            }
                        }
                    }
                }
                isEnabled = false
                onBackPressedDispatcher.onBackPressed()
                isEnabled = true
            }
        })

        buildUI()
        val intent = Intent(this, TransferService::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(intent) else startService(intent)
        bindService(intent, conn, Context.BIND_AUTO_CREATE)

        HistoryDatabase.getInstance(this).onHistoryChanged = {
            runOnUiThread {
                fmDirCache.clear()
                reloadHistoryData()
                reloadFileManagerData()
            }
        }
        reloadHistoryData()
        reloadFileManagerData()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            try {
                ContextCompat.registerReceiver(
                    this,
                    powerWhitelistReceiver,
                    IntentFilter("android.os.action.POWER_SAVE_WHITELIST_CHANGED"),
                    ContextCompat.RECEIVER_EXPORTED
                )
                isPowerReceiverRegistered = true
            } catch (_: Exception) {}
        }
    }

    override fun onStart() {
        super.onStart()
        service?.setAppInBackground(false)
    }

    override fun onPause() {
        saveFmPrefs()
        super.onPause()
    }

    override fun onStop() {
        super.onStop()
        service?.setAppInBackground(true)
    }

    override fun onResume() {
        super.onResume()
        scheduleBgSwitchRefresh()
        syncLogsFromService()
        refreshLocalIpAndQrIfNeeded()
        service?.reconnectLastPeerIfNeeded()
        fmDirCache.clear()
        reloadFileManagerData()
        val night = isNightMode()
        applySystemBarTheme(night)
        applyHistoryToastTheme(night)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            scheduleBgSwitchRefresh()
        }
    }

    override fun onDestroy() {
        closeCameraResources()
        if (bound) unbindService(conn)
        if (isPowerReceiverRegistered) {
            try {
                unregisterReceiver(powerWhitelistReceiver)
            } catch (_: Exception) {}
            isPowerReceiverRegistered = false
        }
        HistoryDatabase.getInstance(this).onHistoryChanged = null
        historyHandler.removeCallbacks(bgRefreshRunnable)
        historySearchRunnable?.let { historyHandler.removeCallbacks(it) }
        historyToastRunnable?.let { historyHandler.removeCallbacks(it) }
        fmSearchRunnable?.let { historyHandler.removeCallbacks(it) }
        fmToastRunnable?.let { historyHandler.removeCallbacks(it) }
        fmRenderRunnable?.let { historyHandler.removeCallbacks(it) }
        super.onDestroy()
    }

    private fun dismissAllInputsAndRevertPort(revertPort: Boolean = true) {
        val v = currentFocus
        if (v is EditText) {
            v.clearFocus()
            val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
            imm.hideSoftInputFromWindow(v.windowToken, 0)
        }
        if (revertPort && ::etListenPort.isInitialized) {
            val curPortStr = (service?.getListenPort() ?: Constants.DEFAULT_PORT).toString()
            if (etListenPort.text.toString() != curPortStr) {
                etListenPort.setText(curPortStr)
            }
        }
    }

    // 点击任意非输入框区域时自动收起键盘，并还原临时启用的“填入”状态
    override fun dispatchTouchEvent(ev: MotionEvent): Boolean {
        val rawX = ev.rawX.toInt()
        val rawY = ev.rawY.toInt()
        if (ev.action == MotionEvent.ACTION_DOWN) {
            touchDownX = ev.rawX
            touchDownY = ev.rawY

            val v = currentFocus
            if (v is EditText) {
                val outRect = Rect()
                v.getGlobalVisibleRect(outRect)
                val hitSaveBtn = (v === etListenPort) && ::btnSavePort.isInitialized &&
                    Rect().also { btnSavePort.getGlobalVisibleRect(it) }.contains(rawX, rawY)
                if (!outRect.contains(rawX, rawY) && !hitSaveBtn) {
                    dismissAllInputsAndRevertPort(revertPort = (v === etListenPort))
                }
            }

            if (isTempFillOverride && currentTab == 0) {
                val rIp = Rect().also { etIp.getGlobalVisibleRect(it) }
                val rCode = Rect().also { etCode.getGlobalVisibleRect(it) }
                val rBtn = Rect().also { btnConnect.getGlobalVisibleRect(it) }
                val rDisc = Rect().also { discoveredContainer.getGlobalVisibleRect(it) }
                if (!rIp.contains(rawX, rawY) &&
                    !rCode.contains(rawX, rawY) &&
                    !rBtn.contains(rawX, rawY) &&
                    !rDisc.contains(rawX, rawY)
                ) {
                    isTempFillOverride = false
                    etIp.setText(savedLockedIp)
                    etCode.setText(savedLockedCode)
                    setConnectionInputsEnabled(false)
                }
            }

            openSwipeLayout?.let { opened ->
                val swipeRect = Rect()
                opened.getGlobalVisibleRect(swipeRect)
                if (!swipeRect.contains(rawX, rawY)) {
                    opened.closeSwipe()
                }
            }

            if (currentTab == 1 && !fmMultiSelect && ::fmBottomBar.isInitialized && fmBottomBar.visibility == View.VISIBLE) {
                val barRect = Rect()
                fmBottomBar.getGlobalVisibleRect(barRect)
                if (!barRect.contains(rawX, rawY) && !isTouchOnFmMoreButton(fmListContainer, rawX, rawY)) {
                    hideFmActionBar()
                }
            }
        } else if (ev.action == MotionEvent.ACTION_MOVE) {
            val slop = ViewConfiguration.get(this).scaledTouchSlop
            if (kotlin.math.abs(ev.rawX - touchDownX) > slop || kotlin.math.abs(ev.rawY - touchDownY) > slop) {
                if (currentFocus is EditText) {
                    dismissAllInputsAndRevertPort(revertPort = true)
                }
            }
        }
        return super.dispatchTouchEvent(ev)
    }

    private fun isNightMode(): Boolean {
        return (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES
    }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()

    private fun applySystemBarTheme(night: Boolean) {
        val barColor = if (night) 0xFF000000.toInt() else 0xFFFFFFFF.toInt()
        window.addFlags(WindowManager.LayoutParams.FLAG_DRAWS_SYSTEM_BAR_BACKGROUNDS)
        window.statusBarColor = barColor
        window.navigationBarColor = barColor
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.insetsController?.setSystemBarsAppearance(
                if (night) 0 else android.view.WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS,
                android.view.WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS
            )
            window.insetsController?.setSystemBarsAppearance(
                if (night) 0 else android.view.WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS,
                android.view.WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS
            )
        } else {
            @Suppress("DEPRECATION")
            var flags = window.decorView.systemUiVisibility
            @Suppress("DEPRECATION")
            flags = if (night) {
                flags and View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR.inv()
            } else {
                flags or View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR
            }
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = flags
        }
    }

    private fun makeRoundedBg(fillColor: Int, strokeColor: Int = Color.TRANSPARENT, radiusDp: Int = 8): android.graphics.drawable.Drawable {
        val radiusPx = dp(radiusDp).toFloat()
        val gd = android.graphics.drawable.GradientDrawable().apply {
            shape = android.graphics.drawable.GradientDrawable.RECTANGLE
            cornerRadius = radiusPx
            setColor(fillColor)
            if (strokeColor != Color.TRANSPARENT) {
                setStroke(dp(1), strokeColor)
            }
        }
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            val mask = android.graphics.drawable.GradientDrawable().apply {
                shape = android.graphics.drawable.GradientDrawable.RECTANGLE
                cornerRadius = radiusPx
                setColor(Color.WHITE)
            }
            android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x26888888),
                gd,
                mask
            )
        } else {
            gd
        }
    }

    private fun makeTabIconDrawable(tabIndex: Int, tintColor: Int): android.graphics.drawable.Drawable {
        return object : android.graphics.drawable.Drawable() {
            private val p = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                style = Paint.Style.STROKE
                strokeWidth = dp(1).coerceAtLeast(2) * 1.35f
                strokeCap = Paint.Cap.ROUND
                strokeJoin = Paint.Join.ROUND
                color = tintColor
            }

            override fun draw(canvas: Canvas) {
                val w = bounds.width().toFloat()
                val h = bounds.height().toFloat()
                if (w <= 0f || h <= 0f) return
                when (tabIndex) {
                    0 -> { // 主页（房子）
                        val path = Path().apply {
                            moveTo(w * 0.16f, h * 0.48f)
                            lineTo(w * 0.50f, h * 0.18f)
                            lineTo(w * 0.84f, h * 0.48f)
                            moveTo(w * 0.25f, h * 0.42f)
                            lineTo(w * 0.25f, h * 0.82f)
                            lineTo(w * 0.75f, h * 0.82f)
                            lineTo(w * 0.75f, h * 0.42f)
                        }
                        canvas.drawPath(path, p)
                    }
                    1 -> { // 文件（文件夹）
                        val path = Path().apply {
                            moveTo(w * 0.16f, h * 0.28f)
                            lineTo(w * 0.42f, h * 0.28f)
                            lineTo(w * 0.50f, h * 0.36f)
                            lineTo(w * 0.84f, h * 0.36f)
                            lineTo(w * 0.84f, h * 0.78f)
                            lineTo(w * 0.16f, h * 0.78f)
                            close()
                        }
                        canvas.drawPath(path, p)
                    }
                    2 -> { // 历史（时钟箭头）
                        val cx = w * 0.50f
                        val cy = h * 0.50f
                        val r = w * 0.33f
                        val oval = RectF(cx - r, cy - r, cx + r, cy + r)
                        canvas.drawArc(oval, -45f, 300f, false, p)
                        canvas.drawLine(cx, cy - r * 0.52f, cx, cy, p)
                        canvas.drawLine(cx, cy, cx + r * 0.42f, cy + r * 0.22f, p)
                    }
                    3 -> { // 设置（齿轮）
                        val cx = w * 0.50f
                        val cy = h * 0.50f
                        val rInner = w * 0.27f
                        val rOuter = w * 0.39f
                        val gearPath = Path()
                        val teeth = 8
                        for (i in 0 until teeth) {
                            val baseDeg = i * (360.0 / teeth)
                            val angles = doubleArrayOf(
                                baseDeg - 11.0,
                                baseDeg - 6.0,
                                baseDeg + 6.0,
                                baseDeg + 11.0
                            )
                            val radii = floatArrayOf(rInner, rOuter, rOuter, rInner)
                            for (k in 0 until 4) {
                                val rad = Math.toRadians(angles[k])
                                val px = cx + radii[k] * Math.cos(rad).toFloat()
                                val py = cy + radii[k] * Math.sin(rad).toFloat()
                                if (i == 0 && k == 0) {
                                    gearPath.moveTo(px, py)
                                } else {
                                    gearPath.lineTo(px, py)
                                }
                            }
                        }
                        gearPath.close()
                        canvas.drawPath(gearPath, p)
                        canvas.drawCircle(cx, cy, w * 0.13f, p)
                    }
                }
            }

            override fun setAlpha(alpha: Int) { p.alpha = alpha }
            override fun setColorFilter(colorFilter: ColorFilter?) { p.colorFilter = colorFilter }
            @Deprecated("Deprecated in Java")
            override fun getOpacity(): Int = PixelFormat.TRANSLUCENT
        }
    }

    private fun makeDeviceMonitorDrawable(tintColor: Int): android.graphics.drawable.Drawable {
        return object : android.graphics.drawable.Drawable() {
            private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                style = Paint.Style.STROKE
                strokeWidth = dp(1).coerceAtLeast(2) * 1.4f
                strokeCap = Paint.Cap.ROUND
                strokeJoin = Paint.Join.ROUND
                color = tintColor
            }

            override fun draw(canvas: Canvas) {
                val w = bounds.width().toFloat()
                val h = bounds.height().toFloat()
                if (w <= 0f || h <= 0f) return

                val padX = w * 0.10f
                val topY = h * 0.16f
                val screenBottom = h * 0.68f
                val rect = RectF(padX, topY, w - padX, screenBottom)
                val corner = w * 0.10f
                canvas.drawRoundRect(rect, corner, corner, strokePaint)

                val cx = w * 0.5f
                val baseY = h * 0.84f
                canvas.drawLine(cx, screenBottom, cx, baseY, strokePaint)
                canvas.drawLine(w * 0.30f, baseY, w * 0.70f, baseY, strokePaint)
            }

            override fun setAlpha(alpha: Int) { strokePaint.alpha = alpha }
            override fun setColorFilter(colorFilter: ColorFilter?) { strokePaint.colorFilter = colorFilter }
            @Deprecated("Deprecated in Java")
            override fun getOpacity(): Int = PixelFormat.TRANSLUCENT
        }
    }

    // 支持在底部导航栏上按住并左右滑动切换页面（手指滑出导航栏上方区域立即停止响应，防高频抖动卡死）
    private inner class NavBarSwipeLayout(context: Context) : LinearLayout(context) {
        private val touchSlop = ViewConfiguration.get(context).scaledTouchSlop
        private var downX = 0f
        private var downY = 0f
        var isDraggingNav = false
            private set
        private var isCancelledOutOfBounds = false
        private var startTab = 0
        private var lastSwitchUptimeMs = 0L

        init {
            isHapticFeedbackEnabled = false
        }

        override fun onInterceptTouchEvent(ev: MotionEvent): Boolean {
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = ev.x
                    downY = ev.y
                    isDraggingNav = false
                    isCancelledOutOfBounds = false
                    startTab = pagePager.targetTabIndex()
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = ev.x - downX
                    val dy = ev.y - downY
                    if (!isDraggingNav && kotlin.math.abs(dx) > touchSlop && kotlin.math.abs(dx) > kotlin.math.abs(dy) * 1.2f) {
                        isDraggingNav = true
                        parent?.requestDisallowInterceptTouchEvent(true)
                        return true
                    }
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    isDraggingNav = false
                    isCancelledOutOfBounds = false
                }
            }
            return super.onInterceptTouchEvent(ev)
        }

        @SuppressLint("ClickableViewAccessibility")
        override fun onTouchEvent(ev: MotionEvent): Boolean {
            val count = navTabViews.size.coerceAtLeast(1)
            val w = width.toFloat().coerceAtLeast(1f)
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = ev.x
                    downY = ev.y
                    isDraggingNav = false
                    isCancelledOutOfBounds = false
                    startTab = pagePager.targetTabIndex()
                    return true
                }
                MotionEvent.ACTION_MOVE -> {
                    // 一旦手指向上滑出导航栏顶部进入上方空白区域（或向下越界），立即停止导航栏滑动切页
                    if (ev.y < 0f || ev.y > height.toFloat()) {
                        isDraggingNav = false
                        isCancelledOutOfBounds = true
                        return true
                    }
                    if (isCancelledOutOfBounds) {
                        return true
                    }

                    val dx = ev.x - downX
                    if (!isDraggingNav && kotlin.math.abs(dx) > touchSlop) {
                        isDraggingNav = true
                    }
                    if (isDraggingNav) {
                        val slotW = w / count
                        val curTarget = pagePager.targetTabIndex()
                        val rawHovered = ((ev.x / w) * count).toInt().coerceIn(0, count - 1)
                        // 增加边界滞回缓冲区，防止手指在“主页”与“文件”交界处快速晃动时每帧重复触发动画
                        val hovered = if (rawHovered != curTarget) {
                            val slotCenter = (rawHovered + 0.5f) * slotW
                            if (kotlin.math.abs(ev.x - slotCenter) <= slotW * 0.42f) rawHovered else curTarget
                        } else {
                            curTarget
                        }
                        val now = SystemClock.uptimeMillis()
                        if (hovered != curTarget && (now - lastSwitchUptimeMs) >= 85L) {
                            lastSwitchUptimeMs = now
                            pagePager.switchToPage(hovered, true)
                        }
                    }
                    return true
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    if (!isCancelledOutOfBounds && isDraggingNav && ev.actionMasked == MotionEvent.ACTION_UP && pagePager.targetTabIndex() == startTab) {
                        val dx = ev.x - downX
                        if (kotlin.math.abs(dx) > touchSlop * 1.5f) {
                            val cur = pagePager.targetTabIndex()
                            val next = if (dx < 0f) (cur + 1).coerceAtMost(count - 1) else (cur - 1).coerceAtLeast(0)
                            if (next != cur) {
                                pagePager.switchToPage(next, true)
                            }
                        }
                    }
                    isDraggingNav = false
                    isCancelledOutOfBounds = false
                    return true
                }
            }
            return super.onTouchEvent(ev)
        }
    }

    // 支持左右滑动切换 4 个页面（仅响应底部导航栏上方的空白区域，统一按屏幕宽度 25% 判定）
    private inner class PageSwipeContainer(context: Context) : FrameLayout(context) {
        private val touchSlop = ViewConfiguration.get(context).scaledTouchSlop
        private var velocityTracker: VelocityTracker? = null
        private var downX = 0f
        private var downY = 0f
        private var isHorizontalPaging = false
        private var ignoreGesture = false
        private var activeAnimator: ValueAnimator? = null
        private var dragOffsetPx = 0f
        private var animatingTargetTab = 0

        init {
            isHapticFeedbackEnabled = false
        }

        fun targetTabIndex(): Int = animatingTargetTab

        private fun isTouchInsidePeerRow(rawX: Float, rawY: Float): Boolean {
            if (currentTab != 0 || !::peersContainer.isInitialized) return false
            val rect = Rect()
            peersContainer.getGlobalVisibleRect(rect)
            return rect.contains(rawX.toInt(), rawY.toInt())
        }

        private fun isTouchInBottomNavZone(rawY: Float): Boolean {
            if (!::floatingNavBar.isInitialized || floatingNavBar.visibility != View.VISIBLE) return false
            val loc = IntArray(2)
            floatingNavBar.getLocationOnScreen(loc)
            val navTopY = loc[1] - dp(4)
            return navTopY > 0 && rawY >= navTopY.toFloat()
        }

        private fun applyPagePositions(offsetPx: Float) {
            dragOffsetPx = offsetPx
            val w = width.toFloat()
            if (w <= 0f) return
            for (i in 0 until childCount) {
                getChildAt(i).translationX = (i - currentTab) * w + offsetPx
            }
        }

        fun switchToPage(targetIndex: Int, animated: Boolean = true) {
            if (currentFocus is EditText) {
                dismissAllInputsAndRevertPort(revertPort = true)
            }
            val clamped = targetIndex.coerceIn(0, (childCount - 1).coerceAtLeast(0))
            animatingTargetTab = clamped

            for (idx in 0 until childCount) {
                getChildAt(idx)?.apply {
                    if (visibility != View.VISIBLE) visibility = View.VISIBLE
                    if (alpha != 1f) alpha = 1f
                }
            }
            if (clamped != 1) {
                if (fmMultiSelect) {
                    exitFmMultiSelect()
                } else if (fmActionSingleFile != null || fmActionSingleTrash != null) {
                    hideFmActionBar()
                }
            }
            activeAnimator?.cancel()
            activeAnimator = null

            val w = width.toFloat()
            if (!animated || w <= 0f) {
                currentTab = clamped
                dragOffsetPx = 0f
                for (i in 0 until childCount) {
                    getChildAt(i).translationX = (i - currentTab) * w
                }
                updateNavBarSelection(clamped)
                return
            }

            // 立即同步 currentTab 与实际视觉位置，防止快速连续切换时重复触发同名页面动画
            val startVisualOffset = (currentTab - clamped) * w + dragOffsetPx
            currentTab = clamped
            dragOffsetPx = startVisualOffset
            for (i in 0 until childCount) {
                getChildAt(i).translationX = (i - currentTab) * w + startVisualOffset
            }
            updateNavBarSelection(clamped)

            activeAnimator = ValueAnimator.ofFloat(startVisualOffset, 0f).apply {
                duration = 220L
                interpolator = DecelerateInterpolator(2.2f)
                addUpdateListener { anim ->
                    val cur = anim.animatedValue as Float
                    dragOffsetPx = cur
                    for (i in 0 until childCount) {
                        getChildAt(i).translationX = (i - currentTab) * w + cur
                    }
                }
                addListener(object : android.animation.AnimatorListenerAdapter() {
                    override fun onAnimationEnd(animation: android.animation.Animator) {
                        dragOffsetPx = 0f
                        for (i in 0 until childCount) {
                            getChildAt(i).translationX = (i - currentTab) * w
                        }
                    }
                })
                start()
            }
        }

        override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
            super.onLayout(changed, left, top, right, bottom)
            val w = (right - left).toFloat()
            for (i in 0 until childCount) {
                getChildAt(i).translationX = (i - currentTab) * w + dragOffsetPx
            }
        }

        override fun onInterceptTouchEvent(ev: MotionEvent): Boolean {
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = ev.x
                    downY = ev.y
                    isHorizontalPaging = false
                    ignoreGesture = isSwipingPeerRow ||
                        openSwipeLayout != null ||
                        (::floatingNavBar.isInitialized && floatingNavBar.isDraggingNav) ||
                        isTouchInBottomNavZone(ev.rawY) ||
                        isTouchInsidePeerRow(ev.rawX, ev.rawY)
                    velocityTracker?.recycle()
                    velocityTracker = VelocityTracker.obtain().apply { addMovement(ev) }
                }
                MotionEvent.ACTION_MOVE -> {
                    if (ignoreGesture || isSwipingPeerRow || (::floatingNavBar.isInitialized && floatingNavBar.isDraggingNav)) {
                        return false
                    }
                    velocityTracker?.addMovement(ev)
                    val dx = ev.x - downX
                    val dy = ev.y - downY
                    if (!isHorizontalPaging && kotlin.math.abs(dx) > touchSlop && kotlin.math.abs(dx) > kotlin.math.abs(dy) * 1.45f) {
                        activeAnimator?.cancel()
                        isHorizontalPaging = true
                        parent?.requestDisallowInterceptTouchEvent(true)
                        return true
                    }
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    velocityTracker?.recycle()
                    velocityTracker = null
                    isHorizontalPaging = false
                }
            }
            return super.onInterceptTouchEvent(ev)
        }

        @SuppressLint("ClickableViewAccessibility")
        override fun onTouchEvent(ev: MotionEvent): Boolean {
            if (ignoreGesture || isSwipingPeerRow || (::floatingNavBar.isInitialized && floatingNavBar.isDraggingNav)) {
                return false
            }
            velocityTracker?.addMovement(ev)
            val w = width.toFloat().coerceAtLeast(1f)
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = ev.x
                    downY = ev.y
                    return true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = ev.x - downX
                    val dy = ev.y - downY
                    if (!isHorizontalPaging && kotlin.math.abs(dx) > touchSlop && kotlin.math.abs(dx) > kotlin.math.abs(dy) * 1.45f) {
                        activeAnimator?.cancel()
                        isHorizontalPaging = true
                        parent?.requestDisallowInterceptTouchEvent(true)
                    }
                    if (isHorizontalPaging) {
                        val atLeftEdge = (currentTab == 0 && dx > 0f)
                        val atRightEdge = (currentTab == childCount - 1 && dx < 0f)
                        val adjusted = if (atLeftEdge || atRightEdge) dx * 0.28f else dx
                        applyPagePositions(adjusted)
                        return true
                    }
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    parent?.requestDisallowInterceptTouchEvent(false)
                    var vx = 0f
                    velocityTracker?.let { vt ->
                        vt.computeCurrentVelocity(1000)
                        vx = vt.xVelocity
                        vt.recycle()
                    }
                    velocityTracker = null
                    val wasPaging = isHorizontalPaging
                    isHorizontalPaging = false
                    if (wasPaging) {
                        // 统一按屏幕宽度百分率判定：滑动超过 25% 屏幕宽度，或滑动超过 12% 且速度 >= 1.6 倍屏宽/秒
                        val distanceRatio = kotlin.math.abs(dragOffsetPx) / w
                        val velocityRatio = kotlin.math.abs(vx) / w
                        val nextTab = when {
                            ev.actionMasked == MotionEvent.ACTION_CANCEL -> currentTab
                            dragOffsetPx < 0f && (distanceRatio >= 0.25f || (distanceRatio >= 0.12f && velocityRatio >= 1.6f)) ->
                                (currentTab + 1).coerceAtMost(childCount - 1)
                            dragOffsetPx > 0f && (distanceRatio >= 0.25f || (distanceRatio >= 0.12f && velocityRatio >= 1.6f)) ->
                                (currentTab - 1).coerceAtLeast(0)
                            else -> currentTab
                        }
                        switchToPage(nextTab, true)
                        return true
                    }
                }
            }
            return true
        }
    }

    private inner class SwipeRevealLayout(
        context: Context,
        private val peerId: String,
        private val reorderGroupView: View,
        private val deleteView: View,
        private val foregroundView: View,
        private val reorderWidthPx: Float,
        private val deleteWidthPx: Float
    ) : FrameLayout(context) {
        private val touchSlop = ViewConfiguration.get(context).scaledTouchSlop
        private val minFlingVelocity = ViewConfiguration.get(context).scaledMinimumFlingVelocity.toFloat()
        private var velocityTracker: VelocityTracker? = null
        private var downX = 0f
        private var downY = 0f
        private var startTransX = 0f
        private var startSide = 0 // 0 = 关闭, -1 = 已展开删除, 1 = 已展开上移/下移
        private var isHorizontalDrag = false

        private fun updateHiddenButtonsVisibility(tx: Float) {
            deleteView.visibility = if (tx < -0.5f) View.VISIBLE else View.INVISIBLE
            reorderGroupView.visibility = if (tx > 0.5f) View.VISIBLE else View.INVISIBLE
        }

        private fun setDraggingState(dragging: Boolean) {
            if (isHorizontalDrag == dragging) return
            isHorizontalDrag = dragging
            isSwipingPeerRow = dragging
            if (!dragging && pendingRefreshAfterSwipe) {
                pendingRefreshAfterSwipe = false
                post { refreshAll() }
            }
        }

        fun closeSwipe(animated: Boolean = true) {
            if (swipedOpenPeerId == peerId) {
                swipedOpenPeerId = null
                swipedOpenSide = 0
            }
            if (openSwipeLayout === this) openSwipeLayout = null
            foregroundView.animate().cancel()
            if (animated) {
                foregroundView.animate()
                    .translationX(0f)
                    .setDuration(220L)
                    .setInterpolator(DecelerateInterpolator(2.2f))
                    .withLayer()
                    .withEndAction {
                        updateHiddenButtonsVisibility(foregroundView.translationX)
                    }
                    .start()
            } else {
                foregroundView.translationX = 0f
                updateHiddenButtonsVisibility(0f)
            }
        }

        fun openSwipeLeft(animated: Boolean = true) {
            if (openSwipeLayout != null && openSwipeLayout !== this) {
                openSwipeLayout?.closeSwipe(true)
            }
            swipedOpenPeerId = peerId
            swipedOpenSide = -1
            openSwipeLayout = this
            updateHiddenButtonsVisibility(-deleteWidthPx)
            foregroundView.animate().cancel()
            if (animated) {
                foregroundView.animate()
                    .translationX(-deleteWidthPx)
                    .setDuration(220L)
                    .setInterpolator(DecelerateInterpolator(2.2f))
                    .withLayer()
                    .start()
            } else {
                foregroundView.translationX = -deleteWidthPx
            }
        }

        fun openSwipeRight(animated: Boolean = true) {
            if (openSwipeLayout != null && openSwipeLayout !== this) {
                openSwipeLayout?.closeSwipe(true)
            }
            swipedOpenPeerId = peerId
            swipedOpenSide = 1
            openSwipeLayout = this
            updateHiddenButtonsVisibility(reorderWidthPx)
            foregroundView.animate().cancel()
            if (animated) {
                foregroundView.animate()
                    .translationX(reorderWidthPx)
                    .setDuration(220L)
                    .setInterpolator(DecelerateInterpolator(2.2f))
                    .withLayer()
                    .start()
            } else {
                foregroundView.translationX = reorderWidthPx
            }
        }

        private fun settleSwipe(isCancel: Boolean) {
            var vx = 0f
            velocityTracker?.let { vt ->
                vt.computeCurrentVelocity(1000)
                vx = vt.xVelocity
                vt.recycle()
            }
            velocityTracker = null

            val curX = foregroundView.translationX
            setDraggingState(false)

            if (isCancel) {
                when (startSide) {
                    -1 -> if (curX <= -deleteWidthPx * 0.55f) openSwipeLeft(true) else closeSwipe(true)
                    1 -> if (curX >= reorderWidthPx * 0.55f) openSwipeRight(true) else closeSwipe(true)
                    else -> closeSwipe(true)
                }
                return
            }

            when (startSide) {
                -1 -> {
                    val shouldKeepOpen = when {
                        vx > minFlingVelocity * 1.4f -> false
                        vx < -minFlingVelocity * 1.5f -> true
                        else -> curX < -deleteWidthPx * 0.55f
                    }
                    if (shouldKeepOpen) openSwipeLeft(true) else closeSwipe(true)
                }
                1 -> {
                    val shouldKeepOpen = when {
                        vx < -minFlingVelocity * 1.4f -> false
                        vx > minFlingVelocity * 1.5f -> true
                        else -> curX > reorderWidthPx * 0.55f
                    }
                    if (shouldKeepOpen) openSwipeRight(true) else closeSwipe(true)
                }
                else -> {
                    if (curX < 0f) {
                        val shouldOpenLeft = when {
                            vx < -minFlingVelocity * 1.5f -> true
                            vx > minFlingVelocity * 1.5f -> false
                            else -> curX < -deleteWidthPx * 0.42f
                        }
                        if (shouldOpenLeft) openSwipeLeft(true) else closeSwipe(true)
                    } else if (curX > 0f) {
                        val shouldOpenRight = when {
                            vx > minFlingVelocity * 1.5f -> true
                            vx < -minFlingVelocity * 1.5f -> false
                            else -> curX > reorderWidthPx * 0.42f
                        }
                        if (shouldOpenRight) openSwipeRight(true) else closeSwipe(true)
                    } else {
                        closeSwipe(true)
                    }
                }
            }
        }

        override fun onInterceptTouchEvent(ev: MotionEvent): Boolean {
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    foregroundView.animate().cancel()
                    downX = ev.x
                    downY = ev.y
                    startTransX = foregroundView.translationX
                    startSide = when {
                        startTransX < -1f -> -1
                        startTransX > 1f -> 1
                        else -> 0
                    }
                    setDraggingState(false)
                    velocityTracker?.recycle()
                    velocityTracker = VelocityTracker.obtain().apply { addMovement(ev) }
                    if (openSwipeLayout != null && openSwipeLayout !== this) {
                        openSwipeLayout?.closeSwipe(true)
                    }
                }
                MotionEvent.ACTION_MOVE -> {
                    velocityTracker?.addMovement(ev)
                    val dx = ev.x - downX
                    val dy = ev.y - downY
                    val canStartSwipe = when (startSide) {
                        1 -> dx < -touchSlop && kotlin.math.abs(dx) > kotlin.math.abs(dy) * 1.35f
                        -1 -> dx > touchSlop && kotlin.math.abs(dx) > kotlin.math.abs(dy) * 1.35f
                        else -> kotlin.math.abs(dx) > touchSlop && kotlin.math.abs(dx) > kotlin.math.abs(dy) * 1.35f
                    }
                    if (!isHorizontalDrag && canStartSwipe) {
                        setDraggingState(true)
                        parent?.requestDisallowInterceptTouchEvent(true)
                        return true
                    }
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    parent?.requestDisallowInterceptTouchEvent(false)
                    val tx = foregroundView.translationX
                    if (isHorizontalDrag || (tx != 0f && tx != -deleteWidthPx && tx != reorderWidthPx)) {
                        settleSwipe(ev.actionMasked == MotionEvent.ACTION_CANCEL)
                    } else {
                        velocityTracker?.recycle()
                        velocityTracker = null
                        setDraggingState(false)
                    }
                }
            }
            return super.onInterceptTouchEvent(ev)
        }

        @SuppressLint("ClickableViewAccessibility")
        override fun onTouchEvent(ev: MotionEvent): Boolean {
            velocityTracker?.addMovement(ev)
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    foregroundView.animate().cancel()
                    downX = ev.x
                    downY = ev.y
                    startTransX = foregroundView.translationX
                    startSide = when {
                        startTransX < -1f -> -1
                        startTransX > 1f -> 1
                        else -> 0
                    }
                    if (velocityTracker == null) {
                        velocityTracker = VelocityTracker.obtain().apply { addMovement(ev) }
                    }
                    return true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = ev.x - downX
                    val dy = ev.y - downY
                    val canStartSwipe = when (startSide) {
                        1 -> dx < -touchSlop && kotlin.math.abs(dx) > kotlin.math.abs(dy) * 1.35f
                        -1 -> dx > touchSlop && kotlin.math.abs(dx) > kotlin.math.abs(dy) * 1.35f
                        else -> kotlin.math.abs(dx) > touchSlop && kotlin.math.abs(dx) > kotlin.math.abs(dy) * 1.35f
                    }
                    if (!isHorizontalDrag && canStartSwipe) {
                        setDraggingState(true)
                        parent?.requestDisallowInterceptTouchEvent(true)
                    }
                    if (isHorizontalDrag) {
                        val raw = startTransX + dx
                        val nextX = when (startSide) {
                            -1 -> raw.coerceIn(-deleteWidthPx, 0f)
                            1 -> raw.coerceIn(0f, reorderWidthPx)
                            else -> raw.coerceIn(-deleteWidthPx, reorderWidthPx)
                        }
                        updateHiddenButtonsVisibility(nextX)
                        foregroundView.translationX = nextX
                        return true
                    }
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    parent?.requestDisallowInterceptTouchEvent(false)
                    val isCancel = (ev.actionMasked == MotionEvent.ACTION_CANCEL)
                    val tx = foregroundView.translationX
                    if (isHorizontalDrag || (tx != 0f && tx != -deleteWidthPx && tx != reorderWidthPx)) {
                        settleSwipe(isCancel)
                        return true
                    }
                    velocityTracker?.recycle()
                    velocityTracker = null
                    setDraggingState(false)
                    if (!isCancel && kotlin.math.abs(tx) > 10f) {
                        closeSwipe(true)
                        return true
                    }
                }
            }
            return super.onTouchEvent(ev)
        }
    }

    private inner class PullToRefreshScrollView(context: Context) : ScrollView(context) {
        private val touchSlop = ViewConfiguration.get(context).scaledTouchSlop
        private var downX = 0f
        private var downY = 0f
        private var hasDown = false
        private var isPulling = false
        private var currentPullOffset = 0f
        private var pullAnimator: ValueAnimator? = null

        private fun computeDampedPullOffset(dy: Float): Float {
            if (dy <= 0f) return 0f
            val maxPull = dp(120).toFloat()
            val raw = dy * 0.55f
            return (maxPull * raw) / (maxPull + raw * 0.55f)
        }

        private fun applyPullOffset(offsetPx: Float, updatePromptText: Boolean = true) {
            val clamped = offsetPx.coerceAtLeast(0f)
            currentPullOffset = clamped
            this.translationY = clamped

            if (!::homeRefreshHeader.isInitialized || !::tvHomeRefreshStatus.isInitialized) return
            val isScanning = (service?.isManualScanning == true)
            if (clamped <= 0.5f && !isScanning) {
                homeRefreshHeader.visibility = View.GONE
                homeRefreshHeader.alpha = 0f
                homeRefreshHeader.translationY = 0f
                return
            }

            homeRefreshHeader.visibility = View.VISIBLE
            val headerH = dp(36).toFloat()
            homeRefreshHeader.alpha = ((clamped - dp(4)) / dp(22).toFloat()).coerceIn(0f, 1f)
            homeRefreshHeader.translationY = (clamped - headerH) * 0.5f

            if (updatePromptText && !isScanning) {
                val threshold = dp(52).toFloat()
                tvHomeRefreshStatus.text = if (clamped >= threshold) "释放立即扫描局域网设备" else "继续下拉扫描局域网设备"
            }
        }

        private fun animatePullOffsetTo(targetOffset: Float, durationMs: Long = 220L, onEnd: (() -> Unit)? = null) {
            pullAnimator?.cancel()
            val start = currentPullOffset
            if (kotlin.math.abs(start - targetOffset) < 0.5f) {
                applyPullOffset(targetOffset, updatePromptText = false)
                onEnd?.invoke()
                return
            }
            pullAnimator = ValueAnimator.ofFloat(start, targetOffset).apply {
                duration = durationMs
                interpolator = DecelerateInterpolator(2.0f)
                addUpdateListener { anim ->
                    applyPullOffset(anim.animatedValue as Float, updatePromptText = false)
                }
                addListener(object : android.animation.AnimatorListenerAdapter() {
                    override fun onAnimationEnd(animation: android.animation.Animator) {
                        pullAnimator = null
                        onEnd?.invoke()
                    }
                })
                start()
            }
        }

        private fun resetPullHeaderIfIdle() {
            if (service?.isManualScanning != true) {
                applyPullOffset(0f, updatePromptText = false)
            }
        }

        private fun handlePullMove(rawY: Float) {
            val svc = service
            if (svc == null || svc.isManualScanning || svc.getLocalIpAddresses().isEmpty()) return
            val dy = rawY - downY
            val damped = computeDampedPullOffset(dy)
            applyPullOffset(damped, updatePromptText = true)
        }

        private fun finishPull(commit: Boolean) {
            if (!isPulling) return
            isPulling = false
            val threshold = dp(52).toFloat()
            val svc = service
            if (commit && currentPullOffset >= threshold && svc != null && !svc.isManualScanning && svc.getLocalIpAddresses().isNotEmpty()) {
                if (::homeRefreshHeader.isInitialized && ::tvHomeRefreshStatus.isInitialized) {
                    homeRefreshHeader.visibility = View.VISIBLE
                    tvHomeRefreshStatus.text = "正在扫描局域网设备..."
                }
                animatePullOffsetTo(dp(40).toFloat(), durationMs = 180L)
                svc.triggerManualLanScan {
                    runOnUiThread {
                        animatePullOffsetTo(0f, durationMs = 220L) {
                            if (::homeRefreshHeader.isInitialized) {
                                homeRefreshHeader.visibility = View.GONE
                            }
                            refreshAll()
                        }
                    }
                }
            } else {
                animatePullOffsetTo(0f, durationMs = 220L)
            }
        }

        private fun setMainScrollDragging(dragging: Boolean) {
            if (isMainScrollDragging == dragging) return
            isMainScrollDragging = dragging
            if (!dragging && pendingRefreshAfterScroll) {
                pendingRefreshAfterScroll = false
                post { refreshAll() }
            }
        }

        override fun onInterceptTouchEvent(ev: MotionEvent): Boolean {
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    pullAnimator?.cancel()
                    downX = ev.rawX
                    downY = ev.rawY
                    hasDown = true
                    isPulling = false
                    setMainScrollDragging(true)
                }
                MotionEvent.ACTION_MOVE -> {
                    if (!hasDown) {
                        downX = ev.rawX
                        downY = ev.rawY
                        hasDown = true
                    }
                    if (scrollY <= 0 && !isSwipingPeerRow && service?.isManualScanning != true) {
                        val dx = ev.rawX - downX
                        val dy = ev.rawY - downY
                        if (dy > touchSlop && kotlin.math.abs(dy) > kotlin.math.abs(dx) * 1.25f) {
                            isPulling = true
                            parent?.requestDisallowInterceptTouchEvent(true)
                            return true
                        }
                    } else if (scrollY > 0) {
                        downX = ev.rawX
                        downY = ev.rawY
                    }
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    hasDown = false
                    isPulling = false
                }
            }
            return super.onInterceptTouchEvent(ev)
        }

        @SuppressLint("ClickableViewAccessibility")
        override fun onTouchEvent(ev: MotionEvent): Boolean {
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    pullAnimator?.cancel()
                    downX = ev.rawX
                    downY = ev.rawY
                    hasDown = true
                    isPulling = false
                    setMainScrollDragging(true)
                }
                MotionEvent.ACTION_MOVE -> {
                    if (!hasDown) {
                        downX = ev.rawX
                        downY = ev.rawY
                        hasDown = true
                    }
                    val dx = ev.rawX - downX
                    val dy = ev.rawY - downY
                    if (!isPulling) {
                        if (scrollY <= 0 && !isSwipingPeerRow && service?.isManualScanning != true &&
                            dy > touchSlop && kotlin.math.abs(dy) > kotlin.math.abs(dx) * 1.25f) {
                            isPulling = true
                            handlePullMove(ev.rawY)
                            return true
                        }
                        if (scrollY > 0) {
                            downX = ev.rawX
                            downY = ev.rawY
                        }
                    } else {
                        // 用户在下拉过程中改为向上滑动（想向下滚动页面查看日志），立即释放下拉状态并交还 ScrollView 滚动
                        if (dy <= 0f) {
                            isPulling = false
                            resetPullHeaderIfIdle()
                            val synthDown = MotionEvent.obtain(ev).apply {
                                action = MotionEvent.ACTION_DOWN
                            }
                            super.onTouchEvent(synthDown)
                            synthDown.recycle()
                            return super.onTouchEvent(ev)
                        }
                        handlePullMove(ev.rawY)
                        return true
                    }
                }
                MotionEvent.ACTION_UP -> {
                    hasDown = false
                    setMainScrollDragging(false)
                    if (isPulling) {
                        finishPull(commit = true)
                        return true
                    }
                }
                MotionEvent.ACTION_CANCEL -> {
                    hasDown = false
                    setMainScrollDragging(false)
                    if (isPulling) {
                        finishPull(commit = false)
                        return true
                    }
                }
            }
            return super.onTouchEvent(ev)
        }
    }

    private fun updateNavBarSelection(selectedIndex: Int) {
        val night = isNightMode()
        val accentColor = if (night) 0xFF0A84FF.toInt() else 0xFF007AFF.toInt()
        val inactiveColor = if (night) 0xCCAEAEB2.toInt() else 0xCC3C3C43.toInt()
        val activePillBg = if (night) 0x330A84FF.toInt() else 0x1F007AFF.toInt()
        val activePillStroke = if (night) 0x4D0A84FF.toInt() else 0x33007AFF.toInt()

        for (slot in navTabViews) {
            val active = (slot.index == selectedIndex)
            slot.pillBg.setColor(if (active) activePillBg else Color.TRANSPARENT)
            slot.pillBg.setStroke(if (active) dp(1) else 0, if (active) activePillStroke else Color.TRANSPARENT)
            val tint = if (active) accentColor else inactiveColor
            slot.iconView.setImageDrawable(makeTabIconDrawable(slot.index, tint))
            slot.labelView.setTextColor(tint)
            slot.labelView.setTypeface(null, if (active) Typeface.BOLD else Typeface.NORMAL)
        }
    }

    private fun applyHistoryToastTheme(night: Boolean) {
        if (!::tvHistoryToast.isInitialized) return
        if (night) {
            tvHistoryToast.setTextColor(0xFF111214.toInt())
            tvHistoryToast.background = makeRoundedBg(0xF2EAECEF.toInt(), 0x4DFFFFFF.toInt(), radiusDp = 18)
        } else {
            tvHistoryToast.setTextColor(Color.WHITE)
            tvHistoryToast.background = makeRoundedBg(0xEB222428.toInt(), 0x33000000.toInt(), radiusDp = 18)
        }
    }

    private fun showHistoryToast(msg: String) {
        if (!::tvHistoryToast.isInitialized) return
        applyHistoryToastTheme(isNightMode())
        historyToastRunnable?.let { historyHandler.removeCallbacks(it) }
        tvHistoryToast.text = msg
        tvHistoryToast.visibility = View.VISIBLE
        val r = Runnable {
            tvHistoryToast.visibility = View.GONE
        }
        historyToastRunnable = r
        historyHandler.postDelayed(r, 1600L)
    }

    private fun reloadHistoryData() {
        if (!::historyListContainer.isInitialized) return
        val cat = historyCategory
        Thread {
            val list = HistoryDatabase.getInstance(this@MainActivity).queryRecordsByCategory(cat)
            runOnUiThread {
                if (cat == historyCategory) {
                    allCategoryHistoryRecords = list
                    val q = if (::etHistorySearch.isInitialized) etHistorySearch.text.toString() else ""
                    applyHistoryFilter(q)
                }
            }
        }.start()
    }

    private fun applyHistoryFilter(rawQuery: String) {
        if (!::historyListContainer.isInitialized) return
        val kw = rawQuery.trim().lowercase(Locale.getDefault())
        val filtered = if (kw.isEmpty()) {
            allCategoryHistoryRecords
        } else {
            allCategoryHistoryRecords.filter { r ->
                val dirLabel = if (r.direction == HistoryDatabase.DIRECTION_RECEIVE) "接收" else "发送"
                r.createdAt.lowercase(Locale.getDefault()).contains(kw) ||
                    r.content.lowercase(Locale.getDefault()).contains(kw) ||
                    r.peerName.lowercase(Locale.getDefault()).contains(kw) ||
                    r.peerIp.lowercase(Locale.getDefault()).contains(kw) ||
                    r.filePath.lowercase(Locale.getDefault()).contains(kw) ||
                    dirLabel.contains(kw)
            }
        }
        renderHistoryList(filtered, kw.isNotEmpty())
    }

    private fun renderHistoryList(items: List<TransferHistoryRecord>, isSearching: Boolean) {
        val night = isNightMode()
        val evenBg = if (night) 0xFF000000.toInt() else 0xFFFFFFFF.toInt()
        val oddBg = if (night) 0xFF102A1A.toInt() else 0xFFEAF7EE.toInt()
        val borderColor = if (night) 0xFF2C2C2E.toInt() else 0xFFD8E2DC.toInt()
        val primaryText = if (night) Color.WHITE else Color.BLACK
        val secondaryText = if (night) 0xFFAEAEB2.toInt() else 0xFF6E6E73.toInt()
        val recvColor = if (night) 0xFF30D158.toInt() else 0xFF248A3D.toInt()
        val sendColor = if (night) 0xFF0A84FF.toInt() else 0xFF007AFF.toInt()

        historyListContainer.removeAllViews()
        if (items.isEmpty()) {
            historyListContainer.addView(TextView(this).apply {
                text = if (isSearching) "未找到匹配的传输历史记录" else "暂无传输历史记录"
                textSize = 13f
                setTextColor(secondaryText)
                gravity = Gravity.CENTER
                setPadding(dp(12), dp(28), dp(12), dp(28))
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                )
            })
            return
        }

        for ((idx, rec) in items.withIndex()) {
            val rowBg = if (idx % 2 == 0) evenBg else oddBg
            val isReceive = (rec.direction == HistoryDatabase.DIRECTION_RECEIVE)

            val itemCard = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                background = makeRoundedBg(rowBg, borderColor, 8)
                setPadding(dp(12), dp(10), dp(12), dp(10))
                isClickable = true
                isLongClickable = true
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                ).apply {
                    bottomMargin = dp(6)
                }
                setOnLongClickListener {
                    val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                    cm.setPrimaryClip(ClipData.newPlainText("传送门", rec.content))
                    performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                    showHistoryToast("已复制到剪贴板")
                    true
                }
            }

            val topMetaRow = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setPadding(0, 0, 0, dp(4))
            }

            val tvDir = TextView(this).apply {
                text = if (isReceive) "接收" else "发送"
                textSize = 11.5f
                setTypeface(null, Typeface.BOLD)
                setTextColor(if (isReceive) recvColor else sendColor)
                background = makeRoundedBg(
                    if (isReceive) 0x2234C759.toInt() else 0x22007AFF.toInt(),
                    radiusDp = 4
                )
                setPadding(dp(6), dp(1), dp(6), dp(1))
            }

            val tvPeerMeta = TextView(this).apply {
                val peerDisplay = if (rec.peerName.isNotEmpty() && rec.peerName != rec.peerIp) {
                    "${rec.peerName} (${rec.peerIp})"
                } else {
                    rec.peerIp
                }
                text = if (peerDisplay.isNotEmpty()) "  $peerDisplay" else ""
                textSize = 12f
                setTextColor(secondaryText)
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                    rightMargin = dp(8)
                }
            }

            val tvTime = TextView(this).apply {
                text = rec.createdAt
                textSize = 11.5f
                setTextColor(secondaryText)
            }

            topMetaRow.addView(tvDir)
            topMetaRow.addView(tvPeerMeta)
            topMetaRow.addView(tvTime)

            val tvContent = TextView(this).apply {
                text = rec.content
                textSize = 13f
                setTextColor(primaryText)
                if (rec.category == HistoryDatabase.CATEGORY_CLIPBOARD) {
                    maxLines = 10
                    ellipsize = TextUtils.TruncateAt.END
                }
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                )
            }

            itemCard.addView(topMetaRow)
            itemCard.addView(tvContent)
            historyListContainer.addView(itemCard)
        }
    }

    private fun showFmToast(msg: String) {
        if (!::tvFmToast.isInitialized) return
        val night = isNightMode()
        if (night) {
            tvFmToast.setTextColor(0xFF111214.toInt())
            tvFmToast.background = makeRoundedBg(0xF2EAECEF.toInt(), 0x4DFFFFFF.toInt(), radiusDp = 18)
        } else {
            tvFmToast.setTextColor(Color.WHITE)
            tvFmToast.background = makeRoundedBg(0xEB222428.toInt(), 0x33000000.toInt(), radiusDp = 18)
        }
        fmToastRunnable?.let { historyHandler.removeCallbacks(it) }
        tvFmToast.text = msg
        tvFmToast.visibility = View.VISIBLE
        val r = Runnable { tvFmToast.visibility = View.GONE }
        fmToastRunnable = r
        historyHandler.postDelayed(r, 1800L)
    }

    private fun saveFmPrefs() {
        // 若当前在“回收站”类别且回收站为空，则保存为“文件”类别
        val effectiveTrashMode = fmIsTrashMode && fmAllTrash.isNotEmpty()
        getSharedPreferences("mfiles_prefs", Context.MODE_PRIVATE).edit()
            .putBoolean("fm_is_trash_mode", effectiveTrashMode)
            .putInt("fm_sort_col", fmSortCol)
            .putInt("fm_sort_order", fmSortOrder)
            .apply()
    }

    private fun switchToFilesCategory() {
        fmIsTrashMode = false
        saveFmPrefs()
        exitFmMultiSelect()
        if (::btnFmTabFiles.isInitialized && ::btnFmTabTrash.isInitialized) {
            val night = isNightMode()
            val primaryTextColor = if (night) Color.WHITE else Color.BLACK
            val secondaryTextColor = if (night) 0xFFAEAEB2.toInt() else 0xFF6E6E73.toInt()
            val activeFmSegColor = if (night) 0xFF2C2C2E.toInt() else Color.WHITE
            btnFmTabFiles.background = makeRoundedBg(activeFmSegColor, radiusDp = 7)
            btnFmTabFiles.setTextColor(primaryTextColor)
            btnFmTabFiles.setTypeface(null, Typeface.BOLD)
            btnFmTabTrash.background = null
            btnFmTabTrash.setTextColor(secondaryTextColor)
            btnFmTabTrash.setTypeface(null, Typeface.NORMAL)
        }
        if (::fmScroll.isInitialized) {
            fmScroll.scrollTo(0, 0)
        }
        reloadFileManagerData()
    }

    private fun updateSortHeadersUI() {
        if (!::tvSortName.isInitialized) return
        fun labelFor(base: String, col: Int): String {
            if (fmSortCol != col || fmSortOrder == FileManagerRepository.SORT_ORDER_NONE) return base
            return if (fmSortOrder == FileManagerRepository.SORT_ORDER_ASC) "$base ▲" else "$base ▼"
        }
        tvSortName.text = labelFor("名称", FileManagerRepository.SORT_COL_NAME)
        tvSortDate.text = labelFor("日期", FileManagerRepository.SORT_COL_DATE)
        tvSortSize.text = labelFor("大小", FileManagerRepository.SORT_COL_SIZE)
    }

    private fun onSortColumnClicked(col: Int) {
        if (fmSortCol != col) {
            fmSortCol = col
            fmSortOrder = FileManagerRepository.SORT_ORDER_ASC
        } else {
            fmSortOrder = when (fmSortOrder) {
                FileManagerRepository.SORT_ORDER_NONE -> FileManagerRepository.SORT_ORDER_ASC
                FileManagerRepository.SORT_ORDER_ASC -> FileManagerRepository.SORT_ORDER_DESC
                else -> FileManagerRepository.SORT_ORDER_NONE
            }
            if (fmSortOrder == FileManagerRepository.SORT_ORDER_NONE) {
                fmSortCol = FileManagerRepository.SORT_COL_NONE
            }
        }
        saveFmPrefs()
        updateSortHeadersUI()
        if (!fmIsTrashMode) {
            val cacheKey = "${fmCurrentDir.canonicalPath}|$fmSortCol|$fmSortOrder"
            fmDirCache[cacheKey]?.let { cached ->
                fmAllFiles = cached
                renderFileManagerList()
            }
        }
        reloadFileManagerData()
    }

    private fun exitFmMultiSelect() {
        fmMultiSelect = false
        fmSelectedKeys.clear()
        hideFmActionBar()
        renderFileManagerList()
    }

    private var lastDismissedFmFileKey: String? = null
    private var lastDismissedFmTrashId: String? = null
    private var lastDismissedFmAtMs: Long = 0L

    private fun hideFmActionBar() {
        if (::fmBottomBar.isInitialized && fmBottomBar.visibility == View.VISIBLE) {
            fmActionSingleFile?.let {
                lastDismissedFmFileKey = it.file.absolutePath
                lastDismissedFmTrashId = null
                lastDismissedFmAtMs = SystemClock.uptimeMillis()
            }
            fmActionSingleTrash?.let {
                lastDismissedFmTrashId = it.trashId
                lastDismissedFmFileKey = null
                lastDismissedFmAtMs = SystemClock.uptimeMillis()
            }
        }
        fmActionSingleFile = null
        fmActionSingleTrash = null
        if (::fmBottomBar.isInitialized) {
            fmBottomBar.removeAllViews()
            fmBottomBar.visibility = View.GONE
        }
    }

    private fun isTouchOnFmMoreButton(parent: ViewGroup, rawX: Int, rawY: Int): Boolean {
        val rect = Rect()
        for (i in 0 until parent.childCount) {
            val child = parent.getChildAt(i)
            if (child.visibility != View.VISIBLE) continue
            if (child.tag == "fm_more_btn") {
                child.getGlobalVisibleRect(rect)
                if (rect.contains(rawX, rawY)) return true
            } else if (child is ViewGroup) {
                if (isTouchOnFmMoreButton(child, rawX, rawY)) return true
            }
        }
        return false
    }

    private fun getCachedFileItemIconDrawable(isDirectory: Boolean, extLower: String, night: Boolean): android.graphics.drawable.Drawable {
        val categoryKey = if (isDirectory) {
            "DIR"
        } else {
            when (extLower) {
                "jpg", "jpeg", "png", "gif", "webp", "bmp", "heic", "heif", "svg", "ico" -> "IMG"
                "mp4", "mkv", "avi", "mov", "wmv", "flv", "webm", "m4v", "3gp" -> "VID"
                "mp3", "wav", "flac", "aac", "ogg", "m4a", "wma" -> "AUD"
                "zip", "rar", "7z", "tar", "gz", "bz2", "xz", "apk", "ipa", "iso", "dmg" -> "ARC"
                "txt", "md", "pdf", "doc", "docx", "xls", "xlsx", "csv", "ppt", "pptx",
                "json", "xml", "html", "css", "js", "ts", "kt", "java", "py", "cpp", "c", "h", "swift", "log", "ini" -> "DOC"
                else -> "BIN"
            }
        }
        val cacheKey = "${if (night) 1 else 0}_$categoryKey"
        fmIconCache[cacheKey]?.let { return it }

        val drawable = object : android.graphics.drawable.Drawable() {
            private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
            private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                style = Paint.Style.STROKE
                strokeWidth = dp(1).coerceAtLeast(2) * 1.2f
                strokeCap = Paint.Cap.ROUND
                strokeJoin = Paint.Join.ROUND
            }

            override fun draw(canvas: Canvas) {
                val w = bounds.width().toFloat()
                val h = bounds.height().toFloat()
                if (w <= 0f || h <= 0f) return

                if (categoryKey == "DIR") {
                    fillPaint.color = if (night) 0xFF0A84FF.toInt() else 0xFF007AFF.toInt()
                    val path = Path().apply {
                        moveTo(w * 0.10f, h * 0.24f)
                        lineTo(w * 0.40f, h * 0.24f)
                        lineTo(w * 0.49f, h * 0.34f)
                        lineTo(w * 0.90f, h * 0.34f)
                        lineTo(w * 0.90f, h * 0.80f)
                        lineTo(w * 0.10f, h * 0.80f)
                        close()
                    }
                    canvas.drawPath(path, fillPaint)
                    return
                }

                val pageColor = when (categoryKey) {
                    "IMG" -> if (night) 0xFF30D158.toInt() else 0xFF28A745.toInt()
                    "VID" -> if (night) 0xFFBF5AF2.toInt() else 0xFF8944AB.toInt()
                    "AUD" -> if (night) 0xFFFF375F.toInt() else 0xFFE0245E.toInt()
                    "ARC" -> if (night) 0xFFFF9F0A.toInt() else 0xFFD97706.toInt()
                    "DOC" -> if (night) 0xFF64D2FF.toInt() else 0xFF007AFF.toInt()
                    else -> if (night) 0xFF98989D.toInt() else 0xFF8E8E93.toInt()
                }

                strokePaint.color = pageColor
                val l = w * 0.18f
                val r = w * 0.82f
                val t = h * 0.12f
                val b = h * 0.88f
                val fold = w * 0.20f

                val docPath = Path().apply {
                    moveTo(l, t)
                    lineTo(r - fold, t)
                    lineTo(r, t + fold)
                    lineTo(r, b)
                    lineTo(l, b)
                    close()
                }
                canvas.drawPath(docPath, strokePaint)
                canvas.drawLine(r - fold, t, r - fold, t + fold, strokePaint)
                canvas.drawLine(r - fold, t + fold, r, t + fold, strokePaint)

                when (categoryKey) {
                    "IMG" -> {
                        fillPaint.color = pageColor
                        canvas.drawCircle(w * 0.36f, h * 0.45f, w * 0.06f, fillPaint)
                        val mtn = Path().apply {
                            moveTo(w * 0.26f, h * 0.74f)
                            lineTo(w * 0.44f, h * 0.54f)
                            lineTo(w * 0.56f, h * 0.66f)
                            lineTo(w * 0.66f, h * 0.56f)
                            lineTo(w * 0.74f, h * 0.74f)
                            close()
                        }
                        canvas.drawPath(mtn, fillPaint)
                    }
                    "VID" -> {
                        fillPaint.color = pageColor
                        val play = Path().apply {
                            moveTo(w * 0.40f, h * 0.42f)
                            lineTo(w * 0.68f, h * 0.57f)
                            lineTo(w * 0.40f, h * 0.72f)
                            close()
                        }
                        canvas.drawPath(play, fillPaint)
                    }
                    "AUD" -> {
                        fillPaint.color = pageColor
                        canvas.drawCircle(w * 0.43f, h * 0.68f, w * 0.08f, fillPaint)
                        canvas.drawLine(w * 0.50f, h * 0.68f, w * 0.50f, h * 0.40f, strokePaint)
                        canvas.drawLine(w * 0.50f, h * 0.40f, w * 0.66f, h * 0.45f, strokePaint)
                    }
                    "ARC" -> {
                        canvas.drawLine(w * 0.50f, h * 0.34f, w * 0.50f, h * 0.76f, strokePaint)
                        canvas.drawLine(w * 0.41f, h * 0.44f, w * 0.59f, h * 0.44f, strokePaint)
                        canvas.drawLine(w * 0.41f, h * 0.56f, w * 0.59f, h * 0.56f, strokePaint)
                        canvas.drawLine(w * 0.41f, h * 0.68f, w * 0.59f, h * 0.68f, strokePaint)
                    }
                    "DOC" -> {
                        canvas.drawLine(w * 0.30f, h * 0.46f, w * 0.70f, h * 0.46f, strokePaint)
                        canvas.drawLine(w * 0.30f, h * 0.60f, w * 0.70f, h * 0.60f, strokePaint)
                        canvas.drawLine(w * 0.30f, h * 0.74f, w * 0.56f, h * 0.74f, strokePaint)
                    }
                    else -> {}
                }
            }

            override fun setAlpha(alpha: Int) {
                fillPaint.alpha = alpha
                strokePaint.alpha = alpha
            }

            override fun setColorFilter(colorFilter: ColorFilter?) {
                fillPaint.colorFilter = colorFilter
                strokePaint.colorFilter = colorFilter
            }

            @Deprecated("Deprecated in Java")
            override fun getOpacity(): Int = PixelFormat.TRANSLUCENT
        }
        fmIconCache[cacheKey] = drawable
        return drawable
    }

    private fun navigateToFmDirectory(targetDir: File) {
        fmLoadGeneration++
        fmRenderRunnable?.let { historyHandler.removeCallbacks(it) }
        fmRenderRunnable = null
        if (fmMultiSelect) {
            fmMultiSelect = false
            fmSelectedKeys.clear()
        }
        hideFmActionBar()
        fmCurrentDir = targetDir
        if (::fmScroll.isInitialized) {
            fmScroll.scrollTo(0, 0)
        }

        // 切换瞬间立即清空上一目录的残留视图（若有缓存则同步秒开，无缓存则先渲染干净的 ".." 首行）
        val cacheKey = "${targetDir.canonicalPath}|$fmSortCol|$fmSortOrder"
        val cached = fmDirCache[cacheKey]
        fmAllFiles = cached ?: emptyList()
        renderFileManagerList(showLoadingPlaceholder = (cached == null))
        reloadFileManagerData()
    }

    private fun reloadFileManagerData() {
        if (!::fmListContainer.isInitialized) return
        val isTrash = fmIsTrashMode
        val col = fmSortCol
        val order = fmSortOrder
        val dir = fmCurrentDir
        val gen = ++fmLoadGeneration

        if (::btnEmptyTrashTop.isInitialized) {
            // 使用 INVISIBLE 保留按钮占位高度，确保“文件”与“回收站”及“传输历史”的 Y 轴完全对齐
            btnEmptyTrashTop.visibility = if (isTrash) View.VISIBLE else View.INVISIBLE
            btnEmptyTrashTop.isEnabled = isTrash
        }
        if (::fmPermissionBanner.isInitialized) {
            fmPermissionBanner.visibility = if (!isTrash && !FileManagerRepository.hasAllFilesAccess()) {
                View.VISIBLE
            } else {
                View.GONE
            }
        }

        Thread {
            if (isTrash) {
                val trashList = FileManagerRepository.listTrash(this@MainActivity, col, order)
                runOnUiThread {
                    if (fmIsTrashMode && gen == fmLoadGeneration) {
                        if (fmAllTrash != trashList || fmListContainer.childCount == 0) {
                            fmAllTrash = trashList
                            renderFileManagerList()
                        }
                        saveFmPrefs()
                    }
                }
            } else {
                val fileList = FileManagerRepository.listDirectory(this@MainActivity, dir, col, order)
                val cacheKey = "${dir.canonicalPath}|$col|$order"
                runOnUiThread {
                    if (!fmIsTrashMode && gen == fmLoadGeneration) {
                        fmDirCache[cacheKey] = fileList
                        if (fmAllFiles != fileList || fmListContainer.childCount == 0) {
                            fmAllFiles = fileList
                            renderFileManagerList()
                        }
                    }
                }
            }
        }.start()
    }

    private fun showRenameDialog(item: ManagedFileItem) {
        val input = EditText(this).apply {
            setText(item.name)
            isSingleLine = true
            val dotIdx = if (!item.isDirectory) item.name.lastIndexOf('.') else -1
            if (dotIdx > 0) {
                setSelection(0, dotIdx)
            } else {
                selectAll()
            }
        }
        val wrap = FrameLayout(this).apply {
            setPadding(dp(20), dp(12), dp(20), dp(4))
            addView(input)
        }
        AlertDialog.Builder(this)
            .setTitle("重命名")
            .setView(wrap)
            .setPositiveButton("确定") { _, _ ->
                val res = FileManagerRepository.renameItem(item, input.text.toString())
                res.onSuccess {
                    fmDirCache.clear()
                    showFmToast("重命名成功")
                    reloadFileManagerData()
                }.onFailure { err ->
                    AlertDialog.Builder(this)
                        .setTitle("重命名失败")
                        .setMessage(err.message ?: "无法重命名")
                        .setPositiveButton("确定", null)
                        .show()
                }
            }
            .setNegativeButton("取消", null)
            .show()
    }

    private fun showSendToPairedDevicesSheet(itemsToSend: List<ManagedFileItem>) {
        val validUris = mutableListOf<Uri>()
        var firstDisplayName = ""
        for (item in itemsToSend) {
            if (item.isDirectory) continue
            if (item.file.exists() && item.file.canRead()) {
                validUris.add(Uri.fromFile(item.file))
                if (firstDisplayName.isEmpty()) firstDisplayName = item.name
            } else if (item.contentUri != null) {
                validUris.add(item.contentUri)
                if (firstDisplayName.isEmpty()) firstDisplayName = item.name
            }
        }
        if (validUris.isEmpty()) {
            showFmToast("没有可发送的文件（请先进入文件夹选择具体文件）")
            return
        }
        val peers = service?.getSavedPeers().orEmpty()
        val night = isNightMode()
        val sheetBg = if (night) 0xFF1C1C1E.toInt() else Color.WHITE
        val textPrimary = if (night) Color.WHITE else Color.BLACK
        val textSecondary = if (night) 0xFFAEAEB2.toInt() else 0xFF6E6E73.toInt()

        val dialog = Dialog(this)
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE)

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = makeRoundedBg(sheetBg, radiusDp = 14)
            setPadding(dp(16), dp(16), dp(16), dp(14))
        }
        root.addView(TextView(this).apply {
            text = "发送至已配对设备"
            textSize = 17f
            setTypeface(null, Typeface.BOLD)
            setTextColor(textPrimary)
            setPadding(0, 0, 0, dp(4))
        })
        root.addView(TextView(this).apply {
            val summary = if (validUris.size == 1) firstDisplayName else "共 ${validUris.size} 个文件"
            text = "待发送：$summary"
            textSize = 12.5f
            setTextColor(textSecondary)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setPadding(0, 0, 0, dp(10))
        })

        if (peers.isEmpty()) {
            root.addView(TextView(this).apply {
                text = "暂无已配对设备，请先在主页连接设备"
                textSize = 13.5f
                setTextColor(textSecondary)
                gravity = Gravity.CENTER
                setPadding(dp(8), dp(22), dp(8), dp(22))
            })
        } else {
            val scroll = ScrollView(this).apply {
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                )
            }
            val listCol = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
            }
            for (peer in peers) {
                val row = LinearLayout(this).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                    background = makeRoundedBg(
                        if (night) 0xFF2C2C2E.toInt() else 0xFFF2F2F7.toInt(),
                        radiusDp = 10
                    )
                    setPadding(dp(12), dp(10), dp(12), dp(10))
                    layoutParams = LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT
                    ).apply { bottomMargin = dp(8) }
                    setOnClickListener {
                        dialog.dismiss()
                        if (peer.connected) {
                            service?.sendFilesToTargets(validUris, listOf(peer.deviceId))
                        } else {
                            val port = if (peer.port > 0) peer.port else Constants.DEFAULT_PORT
                            service?.connectToPeer(peer.ip, port, peer.pairCode)
                            historyHandler.postDelayed({
                                service?.sendFilesToTargets(validUris, listOf(peer.deviceId))
                            }, 800L)
                        }
                        showFmToast("已开始发送到 ${peer.name.ifBlank { peer.ip }}")
                    }
                }
                val infoCol = LinearLayout(this).apply {
                    orientation = LinearLayout.VERTICAL
                    layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                }
                infoCol.addView(TextView(this).apply {
                    text = peer.name.ifBlank { peer.ip }
                    textSize = 14.5f
                    setTypeface(null, Typeface.BOLD)
                    setTextColor(textPrimary)
                })
                infoCol.addView(TextView(this).apply {
                    text = "${peer.ip} · ${if (peer.connected) "在线" else "离线（点击自动连接）"}"
                    textSize = 12f
                    setTextColor(if (peer.connected) 0xFF34C759.toInt() else textSecondary)
                })
                row.addView(infoCol)
                row.addView(TextView(this).apply {
                    text = "发送"
                    textSize = 13f
                    setTypeface(null, Typeface.BOLD)
                    setTextColor(0xFF007AFF.toInt())
                })
                listCol.addView(row)
            }
            scroll.addView(listCol)
            root.addView(scroll)
        }

        val btnCancel = Button(this).apply {
            text = "取消"
            textSize = 14f
            setTextColor(textPrimary)
            background = makeRoundedBg(if (night) 0xFF2C2C2E.toInt() else 0xFFE5E5EA.toInt(), radiusDp = 8)
            stateListAnimator = null
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(38)
            ).apply { topMargin = dp(4) }
            setOnClickListener { dialog.dismiss() }
        }
        root.addView(btnCancel)

        dialog.setContentView(root)
        dialog.window?.apply {
            setBackgroundDrawable(android.graphics.drawable.ColorDrawable(Color.TRANSPARENT))
            setGravity(Gravity.BOTTOM)
            setLayout(
                (resources.displayMetrics.widthPixels * 0.94).toInt(),
                ViewGroup.LayoutParams.WRAP_CONTENT
            )
        }
        dialog.show()
    }

    private fun showFmActionBar(
        buttons: List<Pair<String, () -> Unit>>,
        destructiveLabels: Set<String> = emptySet(),
        anchorRow: View? = null
    ) {
        if (!::fmBottomBar.isInitialized) return
        val night = isNightMode()
        val barBg = if (night) 0xFA26262A.toInt() else 0xFAFFFFFF.toInt()
        val border = if (night) 0xFF4C4C52.toInt() else 0xFFC7C7CC.toInt()

        fmBottomBar.removeAllViews()
        fmBottomBar.background = makeRoundedBg(barBg, border, radiusDp = 12)
        fmBottomBar.elevation = dp(14).toFloat()

        for ((idx, pair) in buttons.withIndex()) {
            val (label, action) = pair
            val isDestructive = destructiveLabels.contains(label)
            val btn = TextView(this).apply {
                text = label
                textSize = 13.5f
                setTypeface(null, Typeface.BOLD)
                gravity = Gravity.CENTER
                setTextColor(
                    when {
                        isDestructive -> 0xFFFF3B30.toInt()
                        label == "取消" -> if (night) 0xFFAEAEB2.toInt() else 0xFF6E6E73.toInt()
                        else -> 0xFF007AFF.toInt()
                    }
                )
                setPadding(dp(4), dp(10), dp(4), dp(10))
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                setOnClickListener { action() }
            }
            fmBottomBar.addView(btn)
            if (idx < buttons.size - 1) {
                fmBottomBar.addView(View(this).apply {
                    setBackgroundColor(border)
                    layoutParams = LinearLayout.LayoutParams(1, dp(20)).apply {
                        gravity = Gravity.CENTER_VERTICAL
                    }
                })
            }
        }

        val sideMarginPx = dp(4)
        if (anchorRow != null && ::filesPageRoot.isInitialized && filesPageRoot.height > 0) {
            val pageLoc = IntArray(2)
            val rowLoc = IntArray(2)
            filesPageRoot.getLocationInWindow(pageLoc)
            anchorRow.getLocationInWindow(rowLoc)
            val rowBottomInPage = (rowLoc[1] - pageLoc[1]) + anchorRow.height

            val widthSpec = View.MeasureSpec.makeMeasureSpec(
                (filesPageRoot.width - sideMarginPx * 2).coerceAtLeast(dp(200)),
                View.MeasureSpec.EXACTLY
            )
            val heightSpec = View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED)
            fmBottomBar.measure(widthSpec, heightSpec)
            val barH = fmBottomBar.measuredHeight.coerceAtLeast(dp(42))

            val maxTop = (filesPageRoot.height - dp(82) - barH).coerceAtLeast(dp(12))
            val targetTop = (rowBottomInPage + dp(4)).coerceIn(dp(12), maxTop)

            fmBottomBar.layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP
            ).apply {
                leftMargin = sideMarginPx
                rightMargin = sideMarginPx
                topMargin = targetTop
            }
        } else {
            fmBottomBar.layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM
            ).apply {
                leftMargin = sideMarginPx
                rightMargin = sideMarginPx
                bottomMargin = dp(78)
            }
        }

        fmBottomBar.visibility = View.VISIBLE
    }

    private fun openSingleFileActionBar(item: ManagedFileItem, anchorRow: View) {
        fmActionSingleFile = item
        showFmActionBar(
            buttons = listOf(
                "重命名" to {
                    val target = fmActionSingleFile
                    hideFmActionBar()
                    if (target != null) showRenameDialog(target)
                },
                "删除" to {
                    val target = fmActionSingleFile
                    hideFmActionBar()
                    if (target != null) {
                        if (!FileManagerRepository.hasAllFilesAccess() && !target.file.canWrite()) {
                            showFmToast("请先开启「所有文件访问权限」再执行删除")
                        } else {
                            Thread {
                                val n = FileManagerRepository.moveToTrash(this@MainActivity, listOf(target))
                                runOnUiThread {
                                    fmDirCache.clear()
                                    if (n > 0) showFmToast("已移至回收站")
                                    reloadFileManagerData()
                                }
                            }.start()
                        }
                    }
                },
                "传送" to {
                    val target = fmActionSingleFile
                    hideFmActionBar()
                    if (target != null) {
                        val sendItems = if (target.isDirectory) {
                            FileManagerRepository.listDirectory(
                                this@MainActivity,
                                target.file,
                                FileManagerRepository.SORT_COL_NONE,
                                FileManagerRepository.SORT_ORDER_NONE
                            ).filter { !it.isDirectory }
                        } else {
                            listOf(target)
                        }
                        showSendToPairedDevicesSheet(sendItems)
                    }
                },
                "取消" to {
                    hideFmActionBar()
                }
            ),
            destructiveLabels = setOf("删除"),
            anchorRow = anchorRow
        )
    }

    private fun openMultiFileActionBar(filteredItems: List<ManagedFileItem>) {
        showFmActionBar(
            buttons = listOf(
                "全选" to {
                    fmSelectedKeys.clear()
                    filteredItems.forEach { fmSelectedKeys.add(it.file.absolutePath) }
                    renderFileManagerList()
                },
                "反选" to {
                    val next = LinkedHashSet<String>()
                    for (it in filteredItems) {
                        val k = it.file.absolutePath
                        if (!fmSelectedKeys.contains(k)) next.add(k)
                    }
                    fmSelectedKeys.clear()
                    fmSelectedKeys.addAll(next)
                    renderFileManagerList()
                },
                "删除" to {
                    val chosen = filteredItems.filter { fmSelectedKeys.contains(it.file.absolutePath) }
                    if (chosen.isEmpty()) {
                        showFmToast("请先勾选要删除的项目")
                    } else if (!FileManagerRepository.hasAllFilesAccess() && chosen.any { !it.file.canWrite() }) {
                        showFmToast("请先开启「所有文件访问权限」再执行删除")
                    } else {
                        exitFmMultiSelect()
                        Thread {
                            val n = FileManagerRepository.moveToTrash(this@MainActivity, chosen)
                            runOnUiThread {
                                fmDirCache.clear()
                                if (n > 0) showFmToast("已将 $n 项移至回收站")
                                reloadFileManagerData()
                            }
                        }.start()
                    }
                },
                "传送" to {
                    val chosen = filteredItems.filter { fmSelectedKeys.contains(it.file.absolutePath) }
                    if (chosen.isEmpty()) {
                        showFmToast("请先勾选要传送的文件")
                    } else {
                        val sendItems = mutableListOf<ManagedFileItem>()
                        for (c in chosen) {
                            if (c.isDirectory) {
                                sendItems.addAll(
                                    FileManagerRepository.listDirectory(
                                        this@MainActivity,
                                        c.file,
                                        FileManagerRepository.SORT_COL_NONE,
                                        FileManagerRepository.SORT_ORDER_NONE
                                    ).filter { !it.isDirectory }
                                )
                            } else {
                                sendItems.add(c)
                            }
                        }
                        exitFmMultiSelect()
                        showSendToPairedDevicesSheet(sendItems)
                    }
                },
                "取消" to {
                    exitFmMultiSelect()
                }
            ),
            destructiveLabels = setOf("删除"),
            anchorRow = null
        )
    }

    private fun openSingleTrashActionBar(target: TrashFileItem, anchorRow: View) {
        fmActionSingleTrash = target
        showFmActionBar(
            buttons = listOf(
                "还原" to {
                    val item = fmActionSingleTrash
                    hideFmActionBar()
                    if (item != null) performRestoreTrashItems(listOf(item))
                },
                "删除" to {
                    val item = fmActionSingleTrash
                    hideFmActionBar()
                    if (item != null) confirmPermanentDeleteTrashItems(listOf(item), exitMulti = false)
                },
                "取消" to {
                    hideFmActionBar()
                }
            ),
            destructiveLabels = setOf("删除"),
            anchorRow = anchorRow
        )
    }

    private fun openMultiTrashActionBar(filteredTrash: List<TrashFileItem>) {
        showFmActionBar(
            buttons = listOf(
                "全选" to {
                    fmSelectedKeys.clear()
                    filteredTrash.forEach { fmSelectedKeys.add(it.trashId) }
                    renderFileManagerList()
                },
                "反选" to {
                    val next = LinkedHashSet<String>()
                    for (it in filteredTrash) {
                        if (!fmSelectedKeys.contains(it.trashId)) next.add(it.trashId)
                    }
                    fmSelectedKeys.clear()
                    fmSelectedKeys.addAll(next)
                    renderFileManagerList()
                },
                "还原" to {
                    val chosen = filteredTrash.filter { fmSelectedKeys.contains(it.trashId) }
                    if (chosen.isEmpty()) {
                        showFmToast("请先勾选要还原的项目")
                    } else {
                        exitFmMultiSelect()
                        performRestoreTrashItems(chosen)
                    }
                },
                "删除" to {
                    val chosen = filteredTrash.filter { fmSelectedKeys.contains(it.trashId) }
                    if (chosen.isEmpty()) {
                        showFmToast("请先勾选要删除的项目")
                    } else {
                        confirmPermanentDeleteTrashItems(chosen, exitMulti = true)
                    }
                },
                "取消" to {
                    exitFmMultiSelect()
                }
            ),
            destructiveLabels = setOf("删除"),
            anchorRow = null
        )
    }

    private fun performRestoreTrashItems(targets: List<TrashFileItem>) {
        Thread {
            val res = FileManagerRepository.restoreFromTrash(this@MainActivity, targets)
            runOnUiThread {
                fmDirCache.clear()
                res.onSuccess { count ->
                    showFmToast("已成功还原 $count 项")
                    reloadFileManagerData()
                }.onFailure { err ->
                    AlertDialog.Builder(this@MainActivity)
                        .setTitle("还原冲突")
                        .setMessage(err.message ?: "还原失败")
                        .setPositiveButton("确定", null)
                        .show()
                    reloadFileManagerData()
                }
            }
        }.start()
    }

    private fun confirmPermanentDeleteTrashItems(targets: List<TrashFileItem>, exitMulti: Boolean) {
        AlertDialog.Builder(this)
            .setTitle("彻底删除")
            .setMessage("确定要从磁盘彻底删除选中的 ${targets.size} 项吗？此操作无法撤销。")
            .setPositiveButton("彻底删除") { _, _ ->
                if (exitMulti) exitFmMultiSelect() else hideFmActionBar()
                Thread {
                    val n = FileManagerRepository.deletePermanently(this@MainActivity, targets)
                    runOnUiThread {
                        if (n > 0) showFmToast("已彻底删除 $n 项")
                        reloadFileManagerData()
                    }
                }.start()
            }
            .setNegativeButton("取消", null)
            .show()
    }

    private fun renderFileManagerList(showLoadingPlaceholder: Boolean = false) {
        if (!::fmListContainer.isInitialized) return
        fmRenderRunnable?.let { historyHandler.removeCallbacks(it) }
        fmRenderRunnable = null
        val renderGen = fmLoadGeneration

        val night = isNightMode()
        val evenBg = if (night) 0xFF000000.toInt() else 0xFFFFFFFF.toInt()
        val oddBg = if (night) 0xFF102A1A.toInt() else 0xFFEAF7EE.toInt()
        val borderColor = if (night) 0xFF2C2C2E.toInt() else 0xFFD8E2DC.toInt()
        val primaryText = if (night) Color.WHITE else Color.BLACK
        val secondaryText = if (night) 0xFFAEAEB2.toInt() else 0xFF6E6E73.toInt()

        val kw = if (::etFmSearch.isInitialized) etFmSearch.text.toString().trim().lowercase(Locale.getDefault()) else ""
        fmListContainer.removeAllViews()

        if (!fmIsTrashMode) {
            val root = FileManagerRepository.getRootDir(this)
            val isSubDir = (fmCurrentDir.canonicalPath != root.canonicalPath)
            val filtered = if (kw.isEmpty()) fmAllFiles else fmAllFiles.filter {
                it.name.lowercase(Locale.getDefault()).contains(kw)
            }

            var visualIndex = 0
            // 子目录下首行永远显示 ".."，通过隐藏两行高度参照确保与普通文件/文件夹行严格等高，超长目录自动折行显示两行
            if (isSubDir) {
                val rel = FileManagerRepository.getRelativePath(root, fmCurrentDir)
                val rowBg = if (visualIndex % 2 == 0) evenBg else oddBg
                visualIndex++
                val upRow = FrameLayout(this).apply {
                    background = makeRoundedBg(rowBg, borderColor, 8)
                    setPadding(dp(12), dp(9), dp(12), dp(9))
                    layoutParams = LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT
                    ).apply { bottomMargin = dp(6) }
                    setOnClickListener {
                        fmCurrentDir.parentFile?.let { parentDir ->
                            navigateToFmDirectory(parentDir)
                        }
                    }
                }

                // 隐藏的两行文本高度参照骨架（与普通行的 infoCol 字体与间距完全一致）
                val heightRefCol = LinearLayout(this).apply {
                    orientation = LinearLayout.VERTICAL
                    visibility = View.INVISIBLE
                    layoutParams = FrameLayout.LayoutParams(
                        FrameLayout.LayoutParams.MATCH_PARENT,
                        FrameLayout.LayoutParams.WRAP_CONTENT
                    )
                }
                heightRefCol.addView(TextView(this).apply {
                    text = ".."
                    textSize = 14f
                    setTypeface(null, Typeface.BOLD)
                    maxLines = 1
                })
                heightRefCol.addView(TextView(this).apply {
                    text = "0000-00-00 00:00:00"
                    textSize = 11.5f
                    maxLines = 1
                    setPadding(0, dp(2), 0, 0)
                })
                upRow.addView(heightRefCol)

                val visibleContent = LinearLayout(this).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                    layoutParams = FrameLayout.LayoutParams(
                        FrameLayout.LayoutParams.MATCH_PARENT,
                        FrameLayout.LayoutParams.WRAP_CONTENT,
                        Gravity.CENTER_VERTICAL
                    )
                }
                visibleContent.addView(ImageView(this).apply {
                    setImageDrawable(getCachedFileItemIconDrawable(isDirectory = true, extLower = "", night = night))
                    layoutParams = LinearLayout.LayoutParams(dp(22), dp(22)).apply {
                        rightMargin = dp(8)
                    }
                })
                visibleContent.addView(TextView(this).apply {
                    text = ".."
                    textSize = 14f
                    setTypeface(null, Typeface.BOLD)
                    setTextColor(primaryText)
                    layoutParams = LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.WRAP_CONTENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT
                    ).apply { rightMargin = dp(10) }
                })
                visibleContent.addView(TextView(this).apply {
                    text = "根目录 / $rel"
                    textSize = 11.5f
                    setTextColor(secondaryText)
                    maxLines = 2
                    ellipsize = TextUtils.TruncateAt.END
                    layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                })
                upRow.addView(visibleContent)
                fmListContainer.addView(upRow)
            }

            if (filtered.isEmpty()) {
                if (!isSubDir && !showLoadingPlaceholder) {
                    fmListContainer.addView(TextView(this).apply {
                        text = if (kw.isNotEmpty()) "未找到匹配的文件" else "当前目录为空"
                        textSize = 13f
                        setTextColor(secondaryText)
                        gravity = Gravity.CENTER
                        setPadding(dp(12), dp(28), dp(12), dp(28))
                    })
                }
                return
            }

            fun appendFileBatch(startIdx: Int, batchSize: Int) {
                if (renderGen != fmLoadGeneration || fmIsTrashMode) return
                val endIdx = minOf(startIdx + batchSize, filtered.size)
                for (i in startIdx until endIdx) {
                    val item = filtered[i]
                    val rowBg = if ((visualIndex + i) % 2 == 0) evenBg else oddBg
                    val key = item.file.absolutePath
                    val checked = fmSelectedKeys.contains(key)

                    lateinit var rowView: LinearLayout
                    rowView = LinearLayout(this).apply {
                        orientation = LinearLayout.HORIZONTAL
                        gravity = Gravity.CENTER_VERTICAL
                        background = makeRoundedBg(rowBg, borderColor, 8)
                        if (fmMultiSelect) {
                            setPadding(dp(12), dp(9), dp(12), dp(9))
                        } else {
                            setPadding(dp(12), 0, 0, 0)
                        }
                        isClickable = true
                        isLongClickable = true
                        layoutParams = LinearLayout.LayoutParams(
                            LinearLayout.LayoutParams.MATCH_PARENT,
                            LinearLayout.LayoutParams.WRAP_CONTENT
                        ).apply { bottomMargin = dp(6) }

                        setOnClickListener {
                            if (fmMultiSelect) {
                                if (fmSelectedKeys.contains(key)) fmSelectedKeys.remove(key) else fmSelectedKeys.add(key)
                                renderFileManagerList()
                                openMultiFileActionBar(filtered)
                            } else {
                                hideFmActionBar()
                                if (item.isDirectory) {
                                    navigateToFmDirectory(item.file)
                                } else {
                                    showSendToPairedDevicesSheet(listOf(item))
                                }
                            }
                        }
                        setOnLongClickListener {
                            performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                            if (!fmMultiSelect) {
                                hideFmActionBar()
                                fmMultiSelect = true
                                fmSelectedKeys.clear()
                            }
                            fmSelectedKeys.add(key)
                            renderFileManagerList()
                            openMultiFileActionBar(filtered)
                            true
                        }
                    }

                    if (fmMultiSelect) {
                        val cb = CheckBox(this).apply {
                            isChecked = checked
                            isClickable = false
                            isFocusable = false
                            layoutParams = LinearLayout.LayoutParams(
                                LinearLayout.LayoutParams.WRAP_CONTENT,
                                LinearLayout.LayoutParams.WRAP_CONTENT
                            ).apply { rightMargin = dp(6) }
                        }
                        rowView.addView(cb)
                    }

                    rowView.addView(ImageView(this).apply {
                        setImageDrawable(getCachedFileItemIconDrawable(item.isDirectory, item.extLower, night))
                        layoutParams = LinearLayout.LayoutParams(dp(22), dp(22)).apply {
                            rightMargin = dp(8)
                        }
                    })

                    val infoCol = LinearLayout(this).apply {
                        orientation = LinearLayout.VERTICAL
                        if (!fmMultiSelect) {
                            setPadding(0, dp(9), 0, dp(9))
                        }
                        layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                            rightMargin = dp(6)
                        }
                    }
                    infoCol.addView(TextView(this).apply {
                        text = item.name
                        textSize = 14f
                        setTypeface(null, if (item.isDirectory) Typeface.BOLD else Typeface.NORMAL)
                        setTextColor(primaryText)
                        maxLines = 1
                        ellipsize = TextUtils.TruncateAt.END
                    })
                    infoCol.addView(TextView(this).apply {
                        val dateStr = item.formattedDate.ifEmpty { FileManagerRepository.formatDateTime(item.lastModifiedMs) }
                        val sizeStr = item.formattedSize.ifEmpty {
                            if (item.isDirectory) "${item.childCount} 项" else FileManagerRepository.formatFileSize(item.byteSize)
                        }
                        text = "$dateStr   ·   $sizeStr"
                        textSize = 11.5f
                        setTextColor(secondaryText)
                        setPadding(0, dp(2), 0, 0)
                    })
                    rowView.addView(infoCol)

                    if (!fmMultiSelect) {
                        val btnMore = TextView(this).apply {
                            tag = "fm_more_btn"
                            text = "\u22EE"
                            textSize = 18f
                            setTypeface(null, Typeface.BOLD)
                            setTextColor(secondaryText)
                            includeFontPadding = false
                            gravity = Gravity.CENTER
                            setPadding(dp(6), 0, dp(10), 0)
                            layoutParams = LinearLayout.LayoutParams(dp(48), LinearLayout.LayoutParams.MATCH_PARENT)
                            setOnClickListener {
                                val now = SystemClock.uptimeMillis()
                                val isSameItemVisible = (fmActionSingleFile?.file?.absolutePath == item.file.absolutePath) &&
                                    ::fmBottomBar.isInitialized && fmBottomBar.visibility == View.VISIBLE
                                val justDismissedSame = (lastDismissedFmFileKey == item.file.absolutePath) &&
                                    (now - lastDismissedFmAtMs < 450L)
                                lastDismissedFmFileKey = null
                                lastDismissedFmTrashId = null
                                if (isSameItemVisible || justDismissedSame) {
                                    hideFmActionBar()
                                } else {
                                    openSingleFileActionBar(item, rowView)
                                }
                            }
                        }
                        rowView.addView(btnMore)
                    }

                    fmListContainer.addView(rowView)
                }

                if (endIdx < filtered.size) {
                    val nextTask = Runnable { appendFileBatch(endIdx, 80) }
                    fmRenderRunnable = nextTask
                    historyHandler.post(nextTask)
                } else {
                    fmRenderRunnable = null
                }
            }

            // 首帧立即渲染前 60 项（覆盖第 1 页和第 2 页），剩余项分批异步追加，消除主线程卡顿
            appendFileBatch(0, 60)
        } else {
            // 回收站列表（同样为所有文件/文件夹显示左侧图标，文本严格左对齐）
            val filteredTrash = if (kw.isEmpty()) fmAllTrash else fmAllTrash.filter {
                it.name.lowercase(Locale.getDefault()).contains(kw) ||
                    it.originalRelativePath.lowercase(Locale.getDefault()).contains(kw)
            }

            if (filteredTrash.isEmpty()) {
                fmListContainer.addView(TextView(this).apply {
                    text = if (kw.isNotEmpty()) "回收站中未找到匹配项" else "回收站为空"
                    textSize = 13f
                    setTextColor(secondaryText)
                    gravity = Gravity.CENTER
                    setPadding(dp(12), dp(28), dp(12), dp(28))
                })
                return
            }

            fun appendTrashBatch(startIdx: Int, batchSize: Int) {
                if (renderGen != fmLoadGeneration || !fmIsTrashMode) return
                val endIdx = minOf(startIdx + batchSize, filteredTrash.size)
                for (idx in startIdx until endIdx) {
                    val item = filteredTrash[idx]
                    val rowBg = if (idx % 2 == 0) evenBg else oddBg
                    val checked = fmSelectedKeys.contains(item.trashId)

                    lateinit var rowView: LinearLayout
                    rowView = LinearLayout(this).apply {
                        orientation = LinearLayout.HORIZONTAL
                        gravity = Gravity.CENTER_VERTICAL
                        background = makeRoundedBg(rowBg, borderColor, 8)
                        setPadding(dp(12), dp(9), dp(12), dp(9))
                        isClickable = true
                        isLongClickable = true
                        layoutParams = LinearLayout.LayoutParams(
                            LinearLayout.LayoutParams.MATCH_PARENT,
                            LinearLayout.LayoutParams.WRAP_CONTENT
                        ).apply { bottomMargin = dp(6) }

                        setOnClickListener {
                            if (fmMultiSelect) {
                                if (fmSelectedKeys.contains(item.trashId)) fmSelectedKeys.remove(item.trashId) else fmSelectedKeys.add(item.trashId)
                                renderFileManagerList()
                                openMultiTrashActionBar(filteredTrash)
                            } else {
                                val now = SystemClock.uptimeMillis()
                                val isSameVisible = (fmActionSingleTrash?.trashId == item.trashId) &&
                                    ::fmBottomBar.isInitialized && fmBottomBar.visibility == View.VISIBLE
                                val justDismissedSame = (lastDismissedFmTrashId == item.trashId) &&
                                    (now - lastDismissedFmAtMs < 450L)
                                lastDismissedFmFileKey = null
                                lastDismissedFmTrashId = null
                                if (isSameVisible || justDismissedSame) {
                                    hideFmActionBar()
                                } else {
                                    openSingleTrashActionBar(item, rowView)
                                }
                            }
                        }
                        setOnLongClickListener {
                            performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                            if (!fmMultiSelect) {
                                hideFmActionBar()
                                fmMultiSelect = true
                                fmSelectedKeys.clear()
                            }
                            fmSelectedKeys.add(item.trashId)
                            renderFileManagerList()
                            openMultiTrashActionBar(filteredTrash)
                            true
                        }
                    }

                    if (fmMultiSelect) {
                        val cb = CheckBox(this).apply {
                            isChecked = checked
                            isClickable = false
                            isFocusable = false
                            layoutParams = LinearLayout.LayoutParams(
                                LinearLayout.LayoutParams.WRAP_CONTENT,
                                LinearLayout.LayoutParams.WRAP_CONTENT
                            ).apply { rightMargin = dp(6) }
                        }
                        rowView.addView(cb)
                    }

                    rowView.addView(ImageView(this).apply {
                        setImageDrawable(getCachedFileItemIconDrawable(item.isDirectory, item.extLower, night))
                        layoutParams = LinearLayout.LayoutParams(dp(22), dp(22)).apply {
                            rightMargin = dp(8)
                        }
                    })

                    val infoCol = LinearLayout(this).apply {
                        orientation = LinearLayout.VERTICAL
                        layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                    }
                    infoCol.addView(TextView(this).apply {
                        text = item.name
                        textSize = 14f
                        setTypeface(null, if (item.isDirectory) Typeface.BOLD else Typeface.NORMAL)
                        setTextColor(primaryText)
                        maxLines = 1
                        ellipsize = TextUtils.TruncateAt.END
                    })
                    infoCol.addView(TextView(this).apply {
                        val dateStr = item.formattedDate.ifEmpty { FileManagerRepository.formatDateTime(item.deletedAtMs) }
                        val sizeStr = item.formattedSize.ifEmpty { FileManagerRepository.formatFileSize(item.byteSize) }
                        text = "$dateStr   ·   $sizeStr   ·   原路径: ${item.originalRelativePath}"
                        textSize = 11.5f
                        setTextColor(secondaryText)
                        maxLines = 1
                        ellipsize = TextUtils.TruncateAt.END
                        setPadding(0, dp(2), 0, 0)
                    })
                    rowView.addView(infoCol)

                    fmListContainer.addView(rowView)
                }

                if (endIdx < filteredTrash.size) {
                    val nextTask = Runnable { appendTrashBatch(endIdx, 80) }
                    fmRenderRunnable = nextTask
                    historyHandler.post(nextTask)
                } else {
                    fmRenderRunnable = null
                }
            }

            appendTrashBatch(0, 60)
        }
    }

    private fun buildUI() {
        val night = isNightMode()
        val cardBgColor = if (night) 0xFF1C1C1E.toInt() else 0xFFF2F2F7.toInt()
        val primaryTextColor = if (night) Color.WHITE else Color.BLACK
        val secondaryTextColor = if (night) 0xFFAEAEB2.toInt() else 0xFF6E6E73.toInt()
        val borderColor = if (night) 0xFF3A3A3C.toInt() else 0xFFD1D1D6.toInt()
        val accentColor = if (night) 0xFF0A84FF.toInt() else 0xFF007AFF.toInt()
        val accentStroke = if (night) 0x660A84FF.toInt() else 0x55007AFF.toInt()
        val destructiveBg = 0x24FF3B30.toInt()
        val destructiveText = if (night) 0xFFFF453A.toInt() else 0xFFFF3B30.toInt()

        val screenRoot = FrameLayout(this).apply {
            setBackgroundColor(if (night) 0xFF000000.toInt() else 0xFFFFFFFF.toInt())
            isFocusable = true
            isFocusableInTouchMode = true
        }

        pagePager = PageSwipeContainer(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        }

        // ==================== 第 1 页：主页（原有全部主控件） ====================
        val homePage = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(12), dp(12), dp(12), 0)
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        }

        // 顶部信息卡片：左侧二维码 + 中间设备名/本机 IP/配对码 + 右侧扫码图标与「关于」按钮
        val topCard = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(10), dp(10), dp(10), dp(10))
            background = makeRoundedBg(cardBgColor)
        }

        val qrSize = dp(88)
        ivQrCode = ImageView(this).apply {
            layoutParams = LinearLayout.LayoutParams(qrSize, qrSize).apply {
                rightMargin = dp(8)
            }
            scaleType = ImageView.ScaleType.FIT_XY
            setBackgroundColor(Color.WHITE)
            setPadding(dp(3), dp(3), dp(3), dp(3))
            setOnClickListener { showZoomedQrDialog() }
        }
        topCard.addView(ivQrCode)

        val headerInfoCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        etDeviceName = EditText(this).apply {
            background = null
            setPadding(0, 0, 0, dp(2))
            textSize = 14f
            setTypeface(null, Typeface.BOLD)
            setTextColor(primaryTextColor)
            hint = "设备名称"
            isSingleLine = true
            maxLines = 1
            imeOptions = EditorInfo.IME_ACTION_DONE
            filters = arrayOf(InputFilter { source, start, end, dest, dstart, dend ->
                val cleanSrc = StringBuilder()
                var i = start
                while (i < end) {
                    val cp = Character.codePointAt(source, i)
                    val cc = Character.charCount(cp)
                    if (!Character.isISOControl(cp) && cp != 0x2028 && cp != 0x2029 && cp != 0xFFFC && cp != 0xFFFD) {
                        cleanSrc.appendCodePoint(cp)
                    }
                    i += cc
                }
                val prefixLen = Character.codePointCount(dest, 0, dstart)
                val suffixLen = Character.codePointCount(dest, dend, dest.length)
                val avail = 20 - (prefixLen + suffixLen)
                if (avail <= 0) return@InputFilter ""
                val srcStr = cleanSrc.toString()
                val srcCount = srcStr.codePointCount(0, srcStr.length)
                if (srcCount <= avail) return@InputFilter srcStr
                val endIdx = srcStr.offsetByCodePoints(0, avail)
                srcStr.substring(0, endIdx)
            })
            setOnEditorActionListener { v, actionId, _ ->
                if (actionId == EditorInfo.IME_ACTION_DONE) {
                    v.clearFocus()
                    val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
                    imm.hideSoftInputFromWindow(v.windowToken, 0)
                    true
                } else false
            }
            setOnFocusChangeListener { _, hasFocus ->
                if (!hasFocus) {
                    val svc = service ?: return@setOnFocusChangeListener
                    val savedName = svc.setDeviceName(text.toString())
                    if (text.toString() != savedName) {
                        setText(savedName)
                    }
                    cachedQrKey = ""
                    refreshLocalIpAndQrIfNeeded()
                }
            }
        }
        tvLocalIp = TextView(this).apply {
            textSize = 12.5f
            setTextColor(secondaryTextColor)
            maxLines = 2
            setPadding(0, dp(1), 0, dp(3))
        }
        tvPairCode = TextView(this).apply {
            textSize = 15.5f
            setTypeface(null, Typeface.BOLD)
            setTextColor(primaryTextColor)
        }
        headerInfoCol.addView(etDeviceName)
        headerInfoCol.addView(tvLocalIp)
        headerInfoCol.addView(tvPairCode)
        topCard.addView(headerInfoCol)

        val rightCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.END
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                qrSize
            )
        }
        btnScan = ImageButton(this).apply {
            setImageResource(R.drawable.btn_scan)
            scaleType = ImageView.ScaleType.FIT_CENTER
            setBackgroundColor(Color.TRANSPARENT)
            setPadding(dp(2), 0, 0, dp(2))
            layoutParams = LinearLayout.LayoutParams(dp(44), dp(44)).apply {
                gravity = Gravity.END
            }
            contentDescription = "扫描二维码"
            setOnClickListener { startQrScanFlow() }
        }

        val rightSpacer = View(this).apply {
            layoutParams = LinearLayout.LayoutParams(1, 0, 1f)
        }

        val btnAbout = Button(this).apply {
            text = "关于"
            textSize = 12f
            setTextColor(accentColor)
            background = makeRoundedBg(if (night) 0xFF2C2C2E.toInt() else 0xFFE5E5EA.toInt(), radiusDp = 12)
            stateListAnimator = null
            elevation = 0f
            minWidth = 0
            minimumWidth = 0
            minHeight = 0
            minimumHeight = 0
            setPadding(dp(12), 0, dp(12), 0)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(26)
            ).apply {
                gravity = Gravity.END
            }
            setOnClickListener { showAboutDialog() }
        }

        rightCol.addView(btnScan)
        rightCol.addView(rightSpacer)
        rightCol.addView(btnAbout)
        topCard.addView(rightCol)
        homePage.addView(topCard)

        // 手动连接区（左半边 IP 与“传送文件”等宽，右半边配对码左边缘与“传送剪贴板”左边缘对齐）
        val inputRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, dp(10), 0, dp(5))
        }
        etIp = EditText(this).apply {
            hint = "目标 IP 地址"
            textSize = 14f
            isSingleLine = true
            background = makeRoundedBg(cardBgColor, borderColor)
            setPadding(dp(10), 0, dp(10), 0)
            layoutParams = LinearLayout.LayoutParams(0, dp(40), 1f).apply {
                rightMargin = dp(5)
            }
        }
        val rightInputGroup = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, dp(40), 1f).apply {
                leftMargin = dp(5)
            }
        }
        etCode = EditText(this).apply {
            hint = "6位配对码"
            textSize = 14f
            isSingleLine = true
            inputType = InputType.TYPE_CLASS_NUMBER
            background = makeRoundedBg(cardBgColor, borderColor)
            setPadding(dp(8), 0, dp(8), 0)
            layoutParams = LinearLayout.LayoutParams(0, dp(40), 1f).apply {
                rightMargin = dp(6)
            }
        }
        btnConnect = Button(this).apply {
            text = "连接"
            textSize = 14f
            setTextColor(Color.WHITE)
            background = makeRoundedBg(accentColor)
            setPadding(0, 0, 0, 0)
            minWidth = 0
            minimumWidth = 0
            minHeight = 0
            minimumHeight = 0
            layoutParams = LinearLayout.LayoutParams(dp(72), dp(40))
            setOnClickListener {
                val ip = etIp.text.toString().trim()
                val code = etCode.text.toString().trim()
                if (ip.isNotEmpty() && code.isNotEmpty()) {
                    val targetPort = service?.getListenPort() ?: Constants.DEFAULT_PORT
                    service?.connectToPeer(ip, targetPort, code, isFreshPair = true)
                } else {
                    appendLog("请填写目标 IP 和 6 位配对码")
                }
            }
        }
        rightInputGroup.addView(etCode)
        rightInputGroup.addView(btnConnect)
        inputRow.addView(etIp)
        inputRow.addView(rightInputGroup)
        homePage.addView(inputRow)

        // 操作按钮栏（左右各占一半，0dp 水平外边距，边缘与上下卡片齐平）
        val actionRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(0, dp(5), 0, dp(8))
        }
        val btnSendFiles = Button(this).apply {
            text = "传送文件"
            textSize = 14f
            setTextColor(Color.WHITE)
            background = makeRoundedBg(accentColor)
            setPadding(0, 0, 0, 0)
            minHeight = 0
            minimumHeight = 0
            layoutParams = LinearLayout.LayoutParams(0, dp(42), 1f).apply {
                rightMargin = dp(5)
            }
            setOnClickListener { filePicker.launch(arrayOf("*/*")) }
        }
        val btnSendClip = Button(this).apply {
            text = "传送剪贴板"
            textSize = 14f
            setTextColor(accentColor)
            background = makeRoundedBg(cardBgColor, accentStroke)
            setPadding(0, 0, 0, 0)
            minHeight = 0
            minimumHeight = 0
            layoutParams = LinearLayout.LayoutParams(0, dp(42), 1f).apply {
                leftMargin = dp(5)
            }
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
        homePage.addView(actionRow)

        val homeScrollFrame = FrameLayout(this).apply {
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f)
        }

        homeRefreshHeader = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            visibility = View.GONE
            alpha = 0f
            setPadding(dp(8), dp(6), dp(8), dp(6))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                dp(36),
                Gravity.TOP
            )
        }
        val refreshSpinner = ProgressBar(this, null, android.R.attr.progressBarStyleSmall).apply {
            layoutParams = LinearLayout.LayoutParams(dp(18), dp(18)).apply {
                rightMargin = dp(8)
            }
        }
        tvHomeRefreshStatus = TextView(this).apply {
            text = "正在扫描局域网设备..."
            textSize = 12.5f
            setTextColor(secondaryTextColor)
        }
        homeRefreshHeader.addView(refreshSpinner)
        homeRefreshHeader.addView(tvHomeRefreshStatus)

        mainScroll = PullToRefreshScrollView(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
            isFillViewport = true
            clipToPadding = false
            setPadding(0, 0, 0, dp(84))
        }

        var lastScrollY = 0
        mainScroll.viewTreeObserver.addOnScrollChangedListener {
            val curY = mainScroll.scrollY
            if (curY != lastScrollY) {
                lastScrollY = curY
                if (!isSwipingPeerRow && openSwipeLayout != null) {
                    openSwipeLayout?.closeSwipe(true)
                }
            }
        }

        val scrollContent = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(0, 0, 0, dp(12))
        }

        scrollContent.addView(TextView(this).apply {
            text = "同层局域网设备（点击填入）："
            textSize = 13f
            setTextColor(secondaryTextColor)
        })
        discoveredContainer = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(0, dp(4), 0, dp(4))
        }
        scrollContent.addView(discoveredContainer)

        scrollContent.addView(TextView(this).apply {
            text = "已配对 / 在线设备（最近连接排在首位）："
            textSize = 13f
            setTextColor(secondaryTextColor)
            setPadding(0, dp(8), 0, dp(4))
        })
        peersContainer = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
        }
        scrollContent.addView(peersContainer)

        scrollContent.addView(TextView(this).apply {
            text = "运行与接收日志（最新在首行）："
            textSize = 13f
            setTextColor(secondaryTextColor)
            setPadding(0, dp(10), 0, dp(4))
        })
        tvLogs = TextView(this).apply {
            textSize = 11.5f
            typeface = Typeface.MONOSPACE
            background = makeRoundedBg(cardBgColor)
            setPadding(dp(10), dp(10), dp(10), dp(10))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
        }
        scrollContent.addView(tvLogs)
        mainScroll.addView(scrollContent)
        homeScrollFrame.addView(homeRefreshHeader)
        homeScrollFrame.addView(mainScroll)
        homePage.addView(homeScrollFrame)

        // ==================== 第 2 页：文件管理 ====================
        filesPageRoot = FrameLayout(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        }

        val fmRootCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(12), dp(12), dp(12), 0)
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        }

        // 顶部标题栏：文件管理 + 清空回收站按钮（文件模式下 INVISIBLE 占位以对齐 Y 轴）
        val fmHeaderRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(4), 0, dp(2), dp(10))
        }
        fmHeaderRow.addView(TextView(this).apply {
            text = "文件管理"
            textSize = 22f
            setTypeface(null, Typeface.BOLD)
            setTextColor(primaryTextColor)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        })
        btnEmptyTrashTop = Button(this).apply {
            text = "清空回收站"
            textSize = 12.5f
            setTextColor(destructiveText)
            background = makeRoundedBg(destructiveBg, radiusDp = 8)
            stateListAnimator = null
            elevation = 0f
            minWidth = 0
            minimumWidth = 0
            minHeight = 0
            minimumHeight = 0
            setPadding(dp(12), 0, dp(12), 0)
            visibility = if (fmIsTrashMode) View.VISIBLE else View.INVISIBLE
            isEnabled = fmIsTrashMode
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(32)
            )
            setOnClickListener {
                if (fmAllTrash.isEmpty()) {
                    showFmToast("回收站已经是空的")
                    switchToFilesCategory()
                    return@setOnClickListener
                }
                AlertDialog.Builder(this@MainActivity)
                    .setTitle("清空回收站")
                    .setMessage("确定要彻底删除回收站中的所有文件吗？此操作无法恢复。")
                    .setPositiveButton("清空") { _, _ ->
                        exitFmMultiSelect()
                        Thread {
                            FileManagerRepository.emptyTrash(this@MainActivity)
                            runOnUiThread {
                                fmAllTrash = emptyList()
                                showFmToast("已清空回收站")
                                switchToFilesCategory()
                            }
                        }.start()
                    }
                    .setNegativeButton("取消", null)
                    .show()
            }
        }
        fmHeaderRow.addView(btnEmptyTrashTop)
        fmRootCol.addView(fmHeaderRow)

        // 分类切换栏：文件 | 回收站
        val fmSegContainer = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            background = makeRoundedBg(cardBgColor, radiusDp = 9)
            setPadding(dp(3), dp(3), dp(3), dp(3))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(36)
            ).apply { bottomMargin = dp(8) }
        }
        val activeFmSegColor = if (night) 0xFF2C2C2E.toInt() else Color.WHITE
        fun updateFmSegUI() {
            val isFiles = !fmIsTrashMode
            btnFmTabFiles.background = if (isFiles) makeRoundedBg(activeFmSegColor, radiusDp = 7) else null
            btnFmTabFiles.setTextColor(if (isFiles) primaryTextColor else secondaryTextColor)
            btnFmTabFiles.setTypeface(null, if (isFiles) Typeface.BOLD else Typeface.NORMAL)

            btnFmTabTrash.background = if (!isFiles) makeRoundedBg(activeFmSegColor, radiusDp = 7) else null
            btnFmTabTrash.setTextColor(if (!isFiles) primaryTextColor else secondaryTextColor)
            btnFmTabTrash.setTypeface(null, if (!isFiles) Typeface.BOLD else Typeface.NORMAL)
        }
        fun switchFmCategory(toTrash: Boolean) {
            if (fmIsTrashMode != toTrash) {
                fmIsTrashMode = toTrash
                saveFmPrefs()
                exitFmMultiSelect()
                updateFmSegUI()
                reloadFileManagerData()
            }
        }
        btnFmTabFiles = TextView(this).apply {
            text = "文件"
            textSize = 13.5f
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.MATCH_PARENT, 1f)
            setOnClickListener { switchFmCategory(false) }
        }
        btnFmTabTrash = TextView(this).apply {
            text = "回收站"
            textSize = 13.5f
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.MATCH_PARENT, 1f)
            setOnClickListener { switchFmCategory(true) }
        }
        updateFmSegUI()
        fmSegContainer.addView(btnFmTabFiles)
        fmSegContainer.addView(btnFmTabTrash)
        fmRootCol.addView(fmSegContainer)

        // Android 11+ 未授予所有文件访问权限时的快捷授权提示条
        fmPermissionBanner = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = makeRoundedBg(0x22FF9500.toInt(), 0x55FF9500.toInt(), 8)
            setPadding(dp(10), dp(6), dp(8), dp(6))
            visibility = if (!fmIsTrashMode && !FileManagerRepository.hasAllFilesAccess()) View.VISIBLE else View.GONE
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply { bottomMargin = dp(8) }
        }
        fmPermissionBanner.addView(TextView(this).apply {
            text = "授予「所有文件访问权限」以管理全目录文件"
            textSize = 12f
            setTextColor(if (night) 0xFFFFB340.toInt() else 0xFFC96A00.toInt())
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        })
        fmPermissionBanner.addView(TextView(this).apply {
            text = "去授权"
            textSize = 12f
            setTypeface(null, Typeface.BOLD)
            setTextColor(accentColor)
            setPadding(dp(8), dp(4), dp(6), dp(4))
            setOnClickListener {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    try {
                        val intent = Intent(
                            android.provider.Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                            Uri.parse("package:$packageName")
                        )
                        startActivity(intent)
                    } catch (_: Exception) {
                        try {
                            startActivity(Intent(android.provider.Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
                        } catch (_: Exception) {}
                    }
                }
            }
        })
        fmRootCol.addView(fmPermissionBanner)

        // 第 2 行：模糊搜索框（250ms 延迟触发）
        val fmSearchWrap = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = makeRoundedBg(cardBgColor, borderColor, 8)
            setPadding(dp(10), 0, dp(6), 0)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(38)
            ).apply { bottomMargin = dp(8) }
        }
        etFmSearch = EditText(this).apply {
            hint = "搜索文件..."
            textSize = 13.5f
            setTextColor(primaryTextColor)
            setHintTextColor(secondaryTextColor)
            background = null
            isSingleLine = true
            imeOptions = EditorInfo.IME_ACTION_SEARCH
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.MATCH_PARENT, 1f)
            addTextChangedListener(object : android.text.TextWatcher {
                override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) {}
                override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) {}
                override fun afterTextChanged(s: android.text.Editable?) {
                    val q = s?.toString().orEmpty()
                    btnClearFmSearch.visibility = if (q.isEmpty()) View.GONE else View.VISIBLE
                    fmSearchRunnable?.let { historyHandler.removeCallbacks(it) }
                    if (q.isEmpty()) {
                        renderFileManagerList()
                    } else {
                        val task = Runnable { renderFileManagerList() }
                        fmSearchRunnable = task
                        historyHandler.postDelayed(task, 250L)
                    }
                }
            })
        }
        btnClearFmSearch = TextView(this).apply {
            text = "✕"
            textSize = 13f
            setTextColor(secondaryTextColor)
            gravity = Gravity.CENTER
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(dp(26), dp(26))
            setOnClickListener { etFmSearch.setText("") }
        }
        fmSearchWrap.addView(etFmSearch)
        fmSearchWrap.addView(btnClearFmSearch)
        fmRootCol.addView(fmSearchWrap)

        // 第 3 行：Filza 风格 3 列可点击排序表头（名称 | 日期 | 大小）
        val sortHeaderRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = makeRoundedBg(cardBgColor, borderColor, 8)
            setPadding(dp(8), dp(6), dp(8), dp(6))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply { bottomMargin = dp(6) }
        }
        fun makeSortColView(colId: Int): TextView {
            return TextView(this).apply {
                textSize = 12.5f
                setTypeface(null, Typeface.BOLD)
                setTextColor(primaryTextColor)
                gravity = Gravity.CENTER
                setPadding(dp(4), dp(2), dp(4), dp(2))
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                setOnClickListener { onSortColumnClicked(colId) }
            }
        }
        tvSortName = makeSortColView(FileManagerRepository.SORT_COL_NAME)
        tvSortDate = makeSortColView(FileManagerRepository.SORT_COL_DATE)
        tvSortSize = makeSortColView(FileManagerRepository.SORT_COL_SIZE)
        updateSortHeadersUI()
        sortHeaderRow.addView(tvSortName)
        sortHeaderRow.addView(tvSortDate)
        sortHeaderRow.addView(tvSortSize)
        fmRootCol.addView(sortHeaderRow)

        fmScroll = ScrollView(this).apply {
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f)
            isFillViewport = true
            clipToPadding = false
            setPadding(0, 0, 0, dp(128))
        }
        var lastFmScrollY = 0
        fmScroll.viewTreeObserver.addOnScrollChangedListener {
            val curY = fmScroll.scrollY
            if (kotlin.math.abs(curY - lastFmScrollY) > dp(2)) {
                lastFmScrollY = curY
                if (!fmMultiSelect && (fmActionSingleFile != null || fmActionSingleTrash != null)) {
                    hideFmActionBar()
                }
            }
        }

        fmListContainer = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(0, 0, 0, dp(12))
        }
        fmScroll.addView(fmListContainer)
        fmRootCol.addView(fmScroll)
        filesPageRoot.addView(fmRootCol)

        // 浮动操作工具栏（单行操作时放在当前文件下方；多选操作时放在底部悬浮栏上方）
        fmBottomBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            visibility = View.GONE
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM
            ).apply {
                leftMargin = dp(4)
                rightMargin = dp(4)
                bottomMargin = dp(78)
            }
        }
        filesPageRoot.addView(fmBottomBar)

        tvFmToast = TextView(this).apply {
            textSize = 13f
            setPadding(dp(18), dp(8), dp(18), dp(8))
            visibility = View.GONE
            elevation = dp(14).toFloat()
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
            ).apply { bottomMargin = dp(132) }
        }
        filesPageRoot.addView(tvFmToast)

        // ==================== 第 3 页：传输历史 ====================
        val historyPage = FrameLayout(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        }

        val historyRootCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(12), dp(12), dp(12), 0)
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        }

        // 顶部标题栏：传输历史 + 清空历史按钮
        val historyHeaderRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(4), 0, dp(2), dp(10))
        }
        historyHeaderRow.addView(TextView(this).apply {
            text = "传输历史"
            textSize = 22f
            setTypeface(null, Typeface.BOLD)
            setTextColor(primaryTextColor)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        })
        val btnClearHistory = Button(this).apply {
            text = "清空历史"
            textSize = 12.5f
            setTextColor(destructiveText)
            background = makeRoundedBg(destructiveBg, radiusDp = 8)
            stateListAnimator = null
            elevation = 0f
            minWidth = 0
            minimumWidth = 0
            minHeight = 0
            minimumHeight = 0
            setPadding(dp(12), 0, dp(12), 0)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(32)
            )
            setOnClickListener {
                val catLabel = if (historyCategory == HistoryDatabase.CATEGORY_CLIPBOARD) "剪贴板历史" else "文件历史"
                AlertDialog.Builder(this@MainActivity)
                    .setTitle("确认清空")
                    .setMessage("确定要清空所有“$catLabel”记录吗？此操作不可恢复。")
                    .setPositiveButton("清空") { _, _ ->
                        val targetCat = historyCategory
                        Thread {
                            HistoryDatabase.getInstance(this@MainActivity).clearByCategory(targetCat)
                            runOnUiThread {
                                showHistoryToast("已清空$catLabel")
                            }
                        }.start()
                    }
                    .setNegativeButton("取消", null)
                    .show()
            }
        }
        historyHeaderRow.addView(btnClearHistory)
        historyRootCol.addView(historyHeaderRow)

        // 并排分段选择器（文件历史 | 剪贴板历史，风格与 iOS 一致）
        val segmentContainer = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            background = makeRoundedBg(cardBgColor, radiusDp = 9)
            setPadding(dp(3), dp(3), dp(3), dp(3))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(36)
            ).apply {
                bottomMargin = dp(8)
            }
        }

        val activeSegColor = if (night) 0xFF2C2C2E.toInt() else Color.WHITE
        fun updateHistorySegmentUI() {
            val isFile = (historyCategory == HistoryDatabase.CATEGORY_FILE)
            btnTabFileHistory.background = if (isFile) makeRoundedBg(activeSegColor, radiusDp = 7) else null
            btnTabFileHistory.setTextColor(if (isFile) primaryTextColor else secondaryTextColor)
            btnTabFileHistory.setTypeface(null, if (isFile) Typeface.BOLD else Typeface.NORMAL)

            btnTabClipHistory.background = if (!isFile) makeRoundedBg(activeSegColor, radiusDp = 7) else null
            btnTabClipHistory.setTextColor(if (!isFile) primaryTextColor else secondaryTextColor)
            btnTabClipHistory.setTypeface(null, if (!isFile) Typeface.BOLD else Typeface.NORMAL)
        }

        fun switchHistoryCategory(newCat: Int) {
            if (newCat != historyCategory) {
                historyCategory = newCat
                getSharedPreferences("mfiles_prefs", Context.MODE_PRIVATE)
                    .edit().putInt("history_selected_category", newCat).apply()
                updateHistorySegmentUI()
                reloadHistoryData()
            }
        }

        btnTabFileHistory = TextView(this).apply {
            text = "文件历史"
            textSize = 13.5f
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.MATCH_PARENT, 1f)
            setOnClickListener { switchHistoryCategory(HistoryDatabase.CATEGORY_FILE) }
        }
        btnTabClipHistory = TextView(this).apply {
            text = "剪贴板历史"
            textSize = 13.5f
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.MATCH_PARENT, 1f)
            setOnClickListener { switchHistoryCategory(HistoryDatabase.CATEGORY_CLIPBOARD) }
        }
        updateHistorySegmentUI()
        segmentContainer.addView(btnTabFileHistory)
        segmentContainer.addView(btnTabClipHistory)
        historyRootCol.addView(segmentContainer)

        // 搜索框置于下方（250ms 延迟模糊搜索）
        val searchBoxWrap = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = makeRoundedBg(cardBgColor, borderColor, 8)
            setPadding(dp(10), 0, dp(6), 0)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(38)
            ).apply {
                bottomMargin = dp(8)
            }
        }
        etHistorySearch = EditText(this).apply {
            hint = "搜索历史记录..."
            textSize = 13.5f
            setTextColor(primaryTextColor)
            setHintTextColor(secondaryTextColor)
            background = null
            isSingleLine = true
            imeOptions = EditorInfo.IME_ACTION_SEARCH
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.MATCH_PARENT, 1f)
            addTextChangedListener(object : android.text.TextWatcher {
                override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) {}
                override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) {}
                override fun afterTextChanged(s: android.text.Editable?) {
                    val q = s?.toString().orEmpty()
                    btnClearHistorySearch.visibility = if (q.isEmpty()) View.GONE else View.VISIBLE
                    historySearchRunnable?.let { historyHandler.removeCallbacks(it) }
                    if (q.isEmpty()) {
                        applyHistoryFilter("")
                    } else {
                        val task = Runnable { applyHistoryFilter(q) }
                        historySearchRunnable = task
                        historyHandler.postDelayed(task, 250L)
                    }
                }
            })
        }
        btnClearHistorySearch = TextView(this).apply {
            text = "✕"
            textSize = 13f
            setTextColor(secondaryTextColor)
            gravity = Gravity.CENTER
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(dp(26), dp(26))
            setOnClickListener {
                etHistorySearch.setText("")
            }
        }
        searchBoxWrap.addView(etHistorySearch)
        searchBoxWrap.addView(btnClearHistorySearch)
        historyRootCol.addView(searchBoxWrap)

        historyScroll = ScrollView(this).apply {
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f)
            isFillViewport = true
            clipToPadding = false
            setPadding(0, 0, 0, dp(84))
        }
        historyListContainer = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(0, 0, 0, dp(12))
        }
        historyScroll.addView(historyListContainer)
        historyRootCol.addView(historyScroll)
        historyPage.addView(historyRootCol)

        tvHistoryToast = TextView(this).apply {
            text = "已复制到剪贴板"
            textSize = 13f
            setPadding(dp(18), dp(8), dp(18), dp(8))
            visibility = View.GONE
            elevation = dp(12).toFloat()
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
            ).apply {
                bottomMargin = dp(86)
            }
        }
        applyHistoryToastTheme(night)
        historyPage.addView(tvHistoryToast)

        // ==================== 第 4 页：设置（后台保活 + 屏幕常亮 + 监听端口号） ====================
        fun makeIosStyleSwitch(initialOn: Boolean): Triple<FrameLayout, android.graphics.drawable.GradientDrawable, View> {
            val track = android.graphics.drawable.GradientDrawable().apply {
                shape = android.graphics.drawable.GradientDrawable.RECTANGLE
                cornerRadius = dp(12).toFloat()
                setColor(
                    if (initialOn) 0xFF34C759.toInt()
                    else (if (night) 0xFF3A3A3C.toInt() else 0xFFD1D1D6.toInt())
                )
            }
            val thumb = View(this).apply {
                background = android.graphics.drawable.GradientDrawable().apply {
                    shape = android.graphics.drawable.GradientDrawable.OVAL
                    setColor(Color.WHITE)
                }
                translationX = if (initialOn) dp(18).toFloat() else 0f
                layoutParams = FrameLayout.LayoutParams(dp(20), dp(20))
            }
            val box = FrameLayout(this).apply {
                background = track
                setPadding(dp(2), dp(2), dp(2), dp(2))
                layoutParams = LinearLayout.LayoutParams(dp(42), dp(24))
                addView(thumb)
            }
            return Triple(box, track, thumb)
        }

        val settingsPage = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(14), dp(16), dp(84))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
            addView(TextView(this@MainActivity).apply {
                text = "设置"
                textSize = 22f
                setTypeface(null, Typeface.BOLD)
                setTextColor(primaryTextColor)
                setPadding(0, 0, 0, dp(12))
            })
        }

        // 1. 监听端口号设置卡片（与 Windows 端功能一致）
        val initialPort = getSharedPreferences("mfiles_prefs", Context.MODE_PRIVATE)
            .getInt("listen_port", Constants.DEFAULT_PORT)
            .let { if (it in 1024..65535) it else Constants.DEFAULT_PORT }

        val portCard = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = makeRoundedBg(cardBgColor, radiusDp = 12)
            setPadding(dp(14), dp(12), dp(14), dp(12))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                bottomMargin = dp(12)
            }
        }
        val portRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val portTitleCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                rightMargin = dp(10)
            }
            addView(TextView(this@MainActivity).apply {
                text = "监听端口号"
                textSize = 15f
                setTypeface(null, Typeface.BOLD)
                setTextColor(primaryTextColor)
            })
            addView(TextView(this@MainActivity).apply {
                text = "默认 ${Constants.DEFAULT_PORT}（范围 1024-65535）"
                textSize = 12f
                setTextColor(secondaryTextColor)
                setPadding(0, dp(2), 0, 0)
            })
        }
        etListenPort = EditText(this).apply {
            setText(initialPort.toString())
            textSize = 14f
            gravity = Gravity.CENTER
            isSingleLine = true
            inputType = InputType.TYPE_CLASS_NUMBER
            imeOptions = EditorInfo.IME_ACTION_DONE
            filters = arrayOf(InputFilter.LengthFilter(5))
            background = makeRoundedBg(if (night) 0xFF2C2C2E.toInt() else Color.WHITE, borderColor, 8)
            setPadding(dp(8), 0, dp(8), 0)
            layoutParams = LinearLayout.LayoutParams(dp(78), dp(36)).apply {
                rightMargin = dp(8)
            }
            setOnFocusChangeListener { _, hasFocus ->
                if (!hasFocus) {
                    val curPort = (service?.getListenPort() ?: Constants.DEFAULT_PORT).toString()
                    if (text.toString() != curPort) setText(curPort)
                }
            }
        }
        btnSavePort = Button(this).apply {
            text = "保存"
            textSize = 13.5f
            setTextColor(Color.WHITE)
            background = makeRoundedBg(accentColor, radiusDp = 8)
            stateListAnimator = null
            elevation = 0f
            minWidth = 0
            minimumWidth = 0
            minHeight = 0
            minimumHeight = 0
            layoutParams = LinearLayout.LayoutParams(dp(64), dp(36))
            setOnClickListener {
                val parsed = etListenPort.text.toString().trim().toIntOrNull()
                if (parsed == null || parsed !in 1024..65535) {
                    tvPortStatus.text = "端口号无效，请输入 1024 ~ 65535 之间的数字"
                    tvPortStatus.setTextColor(destructiveText)
                    tvPortStatus.visibility = View.VISIBLE
                    dismissAllInputsAndRevertPort(revertPort = false)
                    return@setOnClickListener
                }
                val ok = service?.setListenPort(parsed) ?: false
                if (ok) {
                    cachedQrKey = ""
                    refreshLocalIpAndQrIfNeeded()
                    tvPortStatus.text = "已保存并监听端口 $parsed"
                    tvPortStatus.setTextColor(if (night) 0xFF30D158.toInt() else 0xFF34C759.toInt())
                    tvPortStatus.visibility = View.VISIBLE
                }
                dismissAllInputsAndRevertPort(revertPort = false)
            }
        }
        tvPortStatus = TextView(this).apply {
            textSize = 12f
            visibility = View.GONE
            setPadding(0, dp(8), 0, 0)
        }
        portRow.addView(portTitleCol)
        portRow.addView(etListenPort)
        portRow.addView(btnSavePort)
        portCard.addView(portRow)
        portCard.addView(tvPortStatus)
        settingsPage.addView(portCard)

        // 2. 后台保活与屏幕常亮设置卡片
        val toggleCard = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = makeRoundedBg(cardBgColor, radiusDp = 12)
            setPadding(dp(14), dp(6), dp(14), dp(6))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
        }

        val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
        val isIgnoringBatteryOpt = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            pm?.isIgnoringBatteryOptimizations(packageName) == true
        } else true

        val (bgSwitchBox, bgTrack, bgThumb) = makeIosStyleSwitch(isIgnoringBatteryOpt)
        refreshBgSwitchState = {
            val ignored = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                pm?.isIgnoringBatteryOptimizations(packageName) == true
            } else true
            bgTrack.setColor(
                if (ignored) 0xFF34C759.toInt()
                else (if (night) 0xFF3A3A3C.toInt() else 0xFFD1D1D6.toInt())
            )
            bgThumb.translationX = if (ignored) dp(18).toFloat() else 0f
        }

        val bgRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, dp(10), 0, dp(10))
            addView(LinearLayout(this@MainActivity).apply {
                orientation = LinearLayout.VERTICAL
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                    rightMargin = dp(10)
                }
                addView(TextView(this@MainActivity).apply {
                    text = "后台保活"
                    textSize = 15f
                    setTypeface(null, Typeface.BOLD)
                    setTextColor(primaryTextColor)
                })
                addView(TextView(this@MainActivity).apply {
                    text = "忽略电池优化以在锁屏或后台保持设备连接"
                    textSize = 12f
                    setTextColor(secondaryTextColor)
                    setPadding(0, dp(2), 0, 0)
                })
            })
            addView(bgSwitchBox)
            setOnClickListener {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    try {
                        val intent = Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                            data = Uri.fromParts("package", packageName, null)
                        }
                        batteryOptLauncher.launch(intent)
                    } catch (_: Exception) {
                        try {
                            batteryOptLauncher.launch(Intent(android.provider.Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                        } catch (_: Exception) {}
                    }
                    scheduleBgSwitchRefresh()
                }
            }
        }

        val divider = View(this).apply {
            setBackgroundColor(if (night) 0x26FFFFFF.toInt() else 0x1A000000.toInt())
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 1)
        }

        val (keepSwitchBox, keepTrack, keepThumb) = makeIosStyleSwitch(keepScreenOn)
        val keepRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, dp(10), 0, dp(10))
            addView(LinearLayout(this@MainActivity).apply {
                orientation = LinearLayout.VERTICAL
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                    rightMargin = dp(10)
                }
                addView(TextView(this@MainActivity).apply {
                    text = "屏幕常亮"
                    textSize = 15f
                    setTypeface(null, Typeface.BOLD)
                    setTextColor(primaryTextColor)
                })
                addView(TextView(this@MainActivity).apply {
                    text = "传输大文件时保持屏幕唤醒，防止系统休眠"
                    textSize = 12f
                    setTextColor(secondaryTextColor)
                    setPadding(0, dp(2), 0, 0)
                })
            })
            addView(keepSwitchBox)
            setOnClickListener {
                keepScreenOn = !keepScreenOn
                getSharedPreferences("mfiles_prefs", Context.MODE_PRIVATE)
                    .edit().putBoolean("keep_screen_on", keepScreenOn).apply()
                keepTrack.setColor(
                    if (keepScreenOn) 0xFF34C759.toInt()
                    else (if (night) 0xFF3A3A3C.toInt() else 0xFFD1D1D6.toInt())
                )
                keepThumb.translationX = if (keepScreenOn) dp(18).toFloat() else 0f
                updateKeepScreenOnFlag()
            }
        }

        toggleCard.addView(bgRow)
        toggleCard.addView(divider)
        toggleCard.addView(keepRow)
        settingsPage.addView(toggleCard)

        pagePager.addView(homePage)
        pagePager.addView(filesPageRoot)
        pagePager.addView(historyPage)
        pagePager.addView(settingsPage)
        screenRoot.addView(pagePager)

        // ==================== 浮动进度条状态卡片（置于悬浮导航栏上方） ====================
        progressLayout = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            visibility = View.GONE
            background = makeRoundedBg(cardBgColor, borderColor, 12)
            elevation = dp(10).toFloat()
            setPadding(dp(12), dp(10), dp(12), dp(10))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM
            ).apply {
                leftMargin = dp(12)
                rightMargin = dp(12)
                bottomMargin = dp(82)
            }
        }
        tvProgress = TextView(this).apply {
            textSize = 12.5f
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.MIDDLE
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
        }
        progressBar = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply {
            max = 100
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(6)
            }
        }
        btnAbortTransfer = Button(this).apply {
            text = "中止传送"
            textSize = 13.5f
            setTextColor(destructiveText)
            background = makeRoundedBg(destructiveBg)
            setPadding(0, 0, 0, 0)
            minHeight = 0
            minimumHeight = 0
            layoutParams = LinearLayout.LayoutParams(
                dp(168),
                dp(42)
            ).apply {
                gravity = Gravity.CENTER_HORIZONTAL
                topMargin = dp(8)
            }
            setOnClickListener { service?.abortTransfer() }
        }
        progressLayout.addView(tvProgress)
        progressLayout.addView(progressBar)
        progressLayout.addView(btnAbortTransfer)
        screenRoot.addView(progressLayout)

        // ==================== 仿 iOS 26 / iOS 27 App Store 悬浮液态玻璃底部导航栏 ====================
        val glassCapsuleBg = android.graphics.drawable.GradientDrawable(
            android.graphics.drawable.GradientDrawable.Orientation.TOP_BOTTOM,
            if (night) intArrayOf(0xEB26262A.toInt(), 0xEB1A1A1E.toInt())
            else intArrayOf(0xF2FFFFFF.toInt(), 0xECF4F4F8.toInt())
        ).apply {
            shape = android.graphics.drawable.GradientDrawable.RECTANGLE
            cornerRadius = dp(31).toFloat()
            setStroke(dp(1), if (night) 0x33FFFFFF.toInt() else 0x22000000.toInt())
        }

        floatingNavBar = NavBarSwipeLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = glassCapsuleBg
            elevation = dp(10).toFloat()
            setPadding(dp(6), dp(5), dp(6), dp(5))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                dp(60),
                Gravity.BOTTOM
            ).apply {
                leftMargin = dp(18)
                rightMargin = dp(18)
                bottomMargin = dp(12)
            }
        }

        navTabViews.clear()
        val tabTitles = listOf("主页", "文件", "历史", "设置")
        for (i in tabTitles.indices) {
            val pillDrawable = android.graphics.drawable.GradientDrawable().apply {
                shape = android.graphics.drawable.GradientDrawable.RECTANGLE
                cornerRadius = dp(25).toFloat()
            }
            val ivIcon = ImageView(this).apply {
                scaleType = ImageView.ScaleType.FIT_CENTER
                layoutParams = LinearLayout.LayoutParams(dp(20), dp(20))
            }
            val tvLabel = TextView(this).apply {
                text = tabTitles[i]
                textSize = 10.5f
                gravity = Gravity.CENTER
                setPadding(0, dp(2), 0, 0)
            }
            val slotContainer = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                gravity = Gravity.CENTER
                background = pillDrawable
                isHapticFeedbackEnabled = false
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.MATCH_PARENT, 1f).apply {
                    if (i > 0) leftMargin = dp(4)
                }
                addView(ivIcon)
                addView(tvLabel)
                setOnClickListener {
                    if (i == currentTab) {
                        val now = SystemClock.uptimeMillis()
                        if (lastSameTabTapIndex == i && (now - lastSameTabTapMs) <= 200L) {
                            lastSameTabTapIndex = -1
                            lastSameTabTapMs = 0L
                            when (i) {
                                0 -> if (::mainScroll.isInitialized && mainScroll.scrollY > 0) mainScroll.smoothScrollTo(0, 0)
                                1 -> if (::fmScroll.isInitialized && fmScroll.scrollY > 0) fmScroll.smoothScrollTo(0, 0)
                                2 -> if (::historyScroll.isInitialized && historyScroll.scrollY > 0) historyScroll.smoothScrollTo(0, 0)
                            }
                        } else {
                            lastSameTabTapIndex = i
                            lastSameTabTapMs = now
                        }
                    } else {
                        lastSameTabTapIndex = -1
                        lastSameTabTapMs = 0L
                        pagePager.switchToPage(i, true)
                    }
                }
            }
            navTabViews.add(NavTabSlot(slotContainer, pillDrawable, ivIcon, tvLabel, i))
            floatingNavBar.addView(slotContainer)
        }
        updateNavBarSelection(0)
        screenRoot.addView(floatingNavBar)

        setContentView(screenRoot)
        applySystemBarTheme(night)
    }

    private fun bindCallbacks() {
        val svc = service ?: return
        svc.onPeersUpdated = { runOnUiThread { refreshAll() } }
        svc.onDiscoveryUpdated = { runOnUiThread { refreshAll() } }
        svc.onPeerConnected = {
            runOnUiThread {
                isTempFillOverride = false
                activeZoomQrDialog?.dismiss()
                activeZoomQrDialog = null
            }
        }
        svc.onConnectFailed = {
            runOnUiThread {
                if (isTempFillOverride) {
                    isTempFillOverride = false
                    etIp.setText(savedLockedIp)
                    etCode.setText(savedLockedCode)
                    setConnectionInputsEnabled(false)
                }
            }
        }
        svc.onProgressUpdated = { state ->
            runOnUiThread {
                progressHideToken++
                val token = progressHideToken
                if (state.active) {
                    isTransferringActive = true
                    updateKeepScreenOnFlag()
                    progressLayout.visibility = View.VISIBLE
                    mainScroll.setPadding(0, 0, 0, dp(188))
                    tvProgress.text = "${state.label} (${state.percent}%)"
                    progressBar.progress = state.percent
                    btnAbortTransfer.isEnabled = true
                    btnAbortTransfer.alpha = 1.0f
                } else if (state.percent >= 100) {
                    isTransferringActive = true
                    updateKeepScreenOnFlag()
                    progressLayout.visibility = View.VISIBLE
                    mainScroll.setPadding(0, 0, 0, dp(188))
                    tvProgress.text = "${state.label} (100%)"
                    progressBar.progress = 100
                    btnAbortTransfer.isEnabled = false
                    btnAbortTransfer.alpha = 0.45f
                    progressLayout.postDelayed({
                        if (progressHideToken == token) {
                            isTransferringActive = false
                            updateKeepScreenOnFlag()
                            progressLayout.visibility = View.GONE
                            mainScroll.setPadding(0, 0, 0, dp(84))
                            btnAbortTransfer.isEnabled = true
                            btnAbortTransfer.alpha = 1.0f
                        }
                    }, 120L)
                } else {
                    isTransferringActive = false
                    updateKeepScreenOnFlag()
                    progressLayout.visibility = View.GONE
                    mainScroll.setPadding(0, 0, 0, dp(84))
                    btnAbortTransfer.isEnabled = true
                    btnAbortTransfer.alpha = 1.0f
                }
            }
        }
        svc.onLog = { msg -> runOnUiThread { appendLog(msg) } }
    }

    private fun syncLogsFromService() {
        val history = service?.getServiceLogs().orEmpty()
        if (history.isEmpty()) return
        logLines.clear()
        for (line in history) {
            logLines.addLast(line)
        }
        tvLogs.text = logLines.joinToString("\n")
    }

    private fun appendLog(msg: String) {
        val line = if (msg.startsWith("[")) {
            msg
        } else {
            val ts = SimpleDateFormat("HH:mm:ss", Locale.getDefault()).format(Date())
            "[$ts] $msg"
        }
        if (logLines.firstOrNull() == line) return
        logLines.addFirst(line)
        while (logLines.size > 1000) logLines.removeLast()
        tvLogs.text = logLines.joinToString("\n")
    }

    private fun refreshLocalIpAndQrIfNeeded() {
        val svc = service ?: return
        val currentName = svc.getDeviceName()
        if (!etDeviceName.hasFocus() && etDeviceName.text.toString() != currentName) {
            etDeviceName.setText(currentName)
        }
        tvPairCode.text = "配对码：${svc.identity.pairCode}"

        val listenPort = svc.getListenPort()
        val ipList = svc.getLocalIpAddresses()
        val joined = ipList.joinToString("\n").ifEmpty { "未连接 Wi-Fi" }
        val primaryIp = ipList.firstOrNull() ?: "127.0.0.1"
        val qrKey = "$primaryIp:$listenPort:$currentName"

        if (joined != lastDisplayedIpJoined) {
            lastDisplayedIpJoined = joined
            tvLocalIp.text = joined
        }
        if (qrKey != cachedQrKey || cachedQrBitmap == null) {
            cachedQrKey = qrKey
            val payload = QrCodeHelper.buildEncryptedPayload(
                primaryIp,
                listenPort,
                svc.identity.pairCode,
                currentName
            )
            cachedQrBitmap = QrCodeHelper.generateQrBitmapWithIcon(this, payload, dp(240))
            cachedQrBitmap?.let { ivQrCode.setImageBitmap(it) }
        }
    }

    // 点击二维码全屏大图预览，点击任意位置关闭
    private fun showZoomedQrDialog() {
        val bmp = cachedQrBitmap ?: return
        activeZoomQrDialog?.dismiss()

        val dlg = Dialog(this, android.R.style.Theme_Black_NoTitleBar_Fullscreen)
        val container = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setBackgroundColor(0xE6000000.toInt())
            setPadding(dp(24), dp(24), dp(24), dp(24))
        }
        val headerTitle = TextView(this).apply {
            text = "${Constants.APP_NAME} ${BuildConfig.VERSION_NAME}\n作者 ${Constants.APP_AUTHOR}"
            textSize = 16f
            setTypeface(null, Typeface.BOLD)
            setTextColor(Color.WHITE)
            gravity = Gravity.CENTER
            setPadding(0, 0, 0, dp(18))
        }
        val bigDim = (minOf(resources.displayMetrics.widthPixels, resources.displayMetrics.heightPixels) * 0.72f).toInt()
        val bigQr = ImageView(this).apply {
            setImageBitmap(bmp)
            scaleType = ImageView.ScaleType.FIT_XY
            setBackgroundColor(Color.WHITE)
            setPadding(dp(12), dp(12), dp(12), dp(12))
            layoutParams = LinearLayout.LayoutParams(bigDim, bigDim)
        }
        val tip = TextView(this).apply {
            text = "本机固定配对码：${service?.identity?.pairCode.orEmpty()}\n点击任意位置关闭"
            textSize = 15f
            setTextColor(Color.WHITE)
            gravity = Gravity.CENTER
            setPadding(0, dp(18), 0, 0)
        }
        container.addView(headerTitle)
        container.addView(bigQr)
        container.addView(tip)
        container.setOnClickListener { dlg.dismiss() }
        headerTitle.setOnClickListener { dlg.dismiss() }
        bigQr.setOnClickListener { dlg.dismiss() }
        dlg.setOnDismissListener { activeZoomQrDialog = null }
        dlg.setContentView(container)
        activeZoomQrDialog = dlg
        dlg.show()
    }

    private fun setConnectionInputsEnabled(enabled: Boolean) {
        val night = isNightMode()
        val accentColor = if (night) 0xFF0A84FF.toInt() else 0xFF007AFF.toInt()
        etIp.isEnabled = enabled
        etCode.isEnabled = enabled
        etIp.alpha = if (enabled) 1.0f else 0.6f
        etCode.alpha = if (enabled) 1.0f else 0.6f
        btnConnect.isEnabled = enabled
        btnConnect.background = makeRoundedBg(if (enabled) accentColor else 0x598E8E93.toInt())
    }

    private fun refreshAll() {
        val svc = service ?: return
        refreshLocalIpAndQrIfNeeded()
        if (isSwipingPeerRow) {
            pendingRefreshAfterSwipe = true
            return
        }
        if (isMainScrollDragging) {
            pendingRefreshAfterScroll = true
            return
        }

        val night = isNightMode()
        val cardBgColor = if (night) 0xFF1C1C1E.toInt() else 0xFFF2F2F7.toInt()
        val primaryTextColor = if (night) Color.WHITE else Color.BLACK
        val secondaryTextColor = if (night) 0xFFAEAEB2.toInt() else 0xFF6E6E73.toInt()
        val accentColor = if (night) 0xFF0A84FF.toInt() else 0xFF007AFF.toInt()
        val connectedHighlightColor = if (night) 0xFF47C2FF.toInt() else 0xFF0070D9.toInt()
        val onlineGreenColor = if (night) 0xFF30D158.toInt() else 0xFF34C759.toInt()
        val offlineGrayColor = 0xFF8E8E93.toInt()
        val toggleBg = if (night) 0xFF2C2C2E.toInt() else 0xFFE5E5EA.toInt()
        val destructiveSolid = if (night) 0xFFFF453A.toInt() else 0xFFFF3B30.toInt()

        val savedPeers = svc.getSavedPeers()
        val activePeer = savedPeers.firstOrNull { it.connected }
        if (activePeer == null) {
            isTempFillOverride = false
        }
        if (!isTempFillOverride) {
            val locked = (activePeer != null)
            if (activePeer != null) {
                val ipText = if (activePeer.port > 0 && activePeer.port != Constants.DEFAULT_PORT) {
                    "${activePeer.ip}:${activePeer.port}"
                } else {
                    activePeer.ip
                }
                etIp.setText(ipText)
                if (activePeer.pairCode.isNotEmpty()) {
                    etCode.setText(activePeer.pairCode)
                }
            }
            setConnectionInputsEnabled(!locked)
        } else {
            setConnectionInputsEnabled(true)
        }
        // 保持扫码按钮始终可用，支持继续扫码连接多台设备
        btnScan.isEnabled = true
        btnScan.alpha = 1.0f

        refreshDiscovered()

        if (lastRenderedPeers == savedPeers && lastRenderedNightMode == night && peersContainer.childCount > 0) {
            return
        }
        lastRenderedPeers = savedPeers
        lastRenderedNightMode = night

        openSwipeLayout = null
        if (swipedOpenPeerId != null && savedPeers.none { it.deviceId == swipedOpenPeerId }) {
            swipedOpenPeerId = null
        }

        peersContainer.removeAllViews()
        if (savedPeers.isEmpty()) {
            peersContainer.addView(TextView(this).apply {
                text = "暂无已配对设备"
                textSize = 12f
                alpha = 0.65f
                background = makeRoundedBg(cardBgColor)
                setPadding(dp(10), dp(10), dp(10), dp(10))
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                )
            })
        } else {
            val deleteWidthPx = dp(76).toFloat()
            val moveSingleWidthPx = dp(64)
            val reorderWidthPx = (moveSingleWidthPx * 2).toFloat()
            val moveUpSolid = if (night) 0xFF0A84FF.toInt() else 0xFF007AFF.toInt()
            val moveDownSolid = if (night) 0xFF5E5CE6.toInt() else 0xFF5856D6.toInt()

            for (p in savedPeers) {
                val isOnlineOrConnected = p.connected || p.onlineInLan
                val isInitiallyOpenLeft = (swipedOpenPeerId == p.deviceId && swipedOpenSide == -1)
                val isInitiallyOpenRight = (swipedOpenPeerId == p.deviceId && swipedOpenSide == 1)

                val foregroundRow = LinearLayout(this).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                    background = makeRoundedBg(cardBgColor, radiusDp = 8)
                    setPadding(dp(10), dp(8), dp(10), dp(8))
                    layoutParams = FrameLayout.LayoutParams(
                        FrameLayout.LayoutParams.MATCH_PARENT,
                        FrameLayout.LayoutParams.WRAP_CONTENT
                    )
                    translationX = when {
                        isInitiallyOpenLeft -> -deleteWidthPx
                        isInitiallyOpenRight -> reorderWidthPx
                        else -> 0f
                    }
                }

                val ivDeviceIcon = ImageView(this).apply {
                    setImageDrawable(makeDeviceMonitorDrawable(if (isOnlineOrConnected) onlineGreenColor else offlineGrayColor))
                    layoutParams = LinearLayout.LayoutParams(dp(20), dp(20)).apply {
                        rightMargin = dp(10)
                    }
                }

                val textCol = LinearLayout(this).apply {
                    orientation = LinearLayout.VERTICAL
                    layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                        rightMargin = dp(8)
                    }
                }
                val tvName = TextView(this).apply {
                    text = p.name
                    textSize = 13.5f
                    typeface = if (p.connected) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
                    setTextColor(if (p.connected) connectedHighlightColor else primaryTextColor)
                    maxLines = 1
                    ellipsize = TextUtils.TruncateAt.END
                }
                val tvIp = TextView(this).apply {
                    text = "(${p.ip})"
                    textSize = 12f
                    setTextColor(secondaryTextColor)
                    maxLines = 1
                    ellipsize = TextUtils.TruncateAt.END
                    setPadding(0, dp(2), 0, 0)
                }
                textCol.addView(tvName)
                textCol.addView(tvIp)

                // 按钮高度与左侧两行文本总高度匹配，字号放大，易点按且不挤压左侧文本
                val btnHeight = dp(36)
                lateinit var swipeWrapper: SwipeRevealLayout
                val btnToggle = Button(this).apply {
                    text = if (p.connected) "断开" else "连接"
                    textSize = 13.5f
                    setTextColor(accentColor)
                    background = makeRoundedBg(toggleBg, radiusDp = 6)
                    stateListAnimator = null
                    elevation = 0f
                    clipToOutline = true
                    minWidth = 0
                    minimumWidth = 0
                    minHeight = 0
                    minimumHeight = 0
                    gravity = Gravity.CENTER
                    setPadding(dp(12), 0, dp(12), 0)
                    layoutParams = LinearLayout.LayoutParams(dp(84), btnHeight)
                    setOnClickListener {
                        if (kotlin.math.abs(foregroundRow.translationX) > 10f) {
                            swipeWrapper.closeSwipe(true)
                            return@setOnClickListener
                        }
                        if (p.connected) svc.disconnectPeer(p.deviceId)
                        else svc.connectToPeer(p.ip, if (p.port > 0) p.port else Constants.DEFAULT_PORT, p.pairCode)
                    }
                }

                foregroundRow.addView(ivDeviceIcon)
                foregroundRow.addView(textCol)
                foregroundRow.addView(btnToggle)

                // 左侧右滑操作组：上移 | 下移
                val reorderGroup = LinearLayout(this).apply {
                    orientation = LinearLayout.HORIZONTAL
                    visibility = if (isInitiallyOpenRight) View.VISIBLE else View.INVISIBLE
                    layoutParams = FrameLayout.LayoutParams(
                        moveSingleWidthPx * 2,
                        FrameLayout.LayoutParams.MATCH_PARENT,
                        Gravity.START or Gravity.CENTER_VERTICAL
                    )
                }
                val btnMoveUp = Button(this).apply {
                    text = "上移"
                    textSize = 13.5f
                    setTypeface(null, Typeface.BOLD)
                    setTextColor(Color.WHITE)
                    background = makeRoundedBg(moveUpSolid, radiusDp = 8)
                    stateListAnimator = null
                    elevation = 0f
                    minWidth = 0
                    minimumWidth = 0
                    minHeight = 0
                    minimumHeight = 0
                    gravity = Gravity.CENTER
                    setPadding(0, 0, 0, 0)
                    layoutParams = LinearLayout.LayoutParams(moveSingleWidthPx, LinearLayout.LayoutParams.MATCH_PARENT)
                    setOnClickListener {
                        swipedOpenPeerId = null
                        swipedOpenSide = 0
                        openSwipeLayout = null
                        swipeWrapper.closeSwipe(true)
                        svc.movePeerUp(p.deviceId)
                    }
                }
                val btnMoveDown = Button(this).apply {
                    text = "下移"
                    textSize = 13.5f
                    setTypeface(null, Typeface.BOLD)
                    setTextColor(Color.WHITE)
                    background = makeRoundedBg(moveDownSolid, radiusDp = 8)
                    stateListAnimator = null
                    elevation = 0f
                    minWidth = 0
                    minimumWidth = 0
                    minHeight = 0
                    minimumHeight = 0
                    gravity = Gravity.CENTER
                    setPadding(0, 0, 0, 0)
                    layoutParams = LinearLayout.LayoutParams(moveSingleWidthPx, LinearLayout.LayoutParams.MATCH_PARENT)
                    setOnClickListener {
                        swipedOpenPeerId = null
                        swipedOpenSide = 0
                        openSwipeLayout = null
                        swipeWrapper.closeSwipe(true)
                        svc.movePeerDown(p.deviceId)
                    }
                }
                reorderGroup.addView(btnMoveUp)
                reorderGroup.addView(btnMoveDown)

                // 右侧左滑操作：删除
                val btnDel = Button(this).apply {
                    text = "删除"
                    textSize = 13.5f
                    setTypeface(null, Typeface.BOLD)
                    setTextColor(Color.WHITE)
                    background = makeRoundedBg(destructiveSolid, radiusDp = 8)
                    visibility = if (isInitiallyOpenLeft) View.VISIBLE else View.INVISIBLE
                    stateListAnimator = null
                    elevation = 0f
                    minWidth = 0
                    minimumWidth = 0
                    minHeight = 0
                    minimumHeight = 0
                    gravity = Gravity.CENTER
                    setPadding(0, 0, 0, 0)
                    layoutParams = FrameLayout.LayoutParams(
                        dp(76),
                        FrameLayout.LayoutParams.MATCH_PARENT,
                        Gravity.END or Gravity.CENTER_VERTICAL
                    )
                    setOnClickListener {
                        swipedOpenPeerId = null
                        swipedOpenSide = 0
                        openSwipeLayout = null
                        swipeWrapper.closeSwipe(true)
                        AlertDialog.Builder(this@MainActivity)
                            .setTitle("确认删除配对")
                            .setMessage("确定要删除已配对设备“${p.name}”吗？删除后下次连接需要重新输入6位配对码。")
                            .setPositiveButton("删除") { _, _ ->
                                svc.forgetPeer(p.deviceId)
                            }
                            .setNegativeButton("取消", null)
                            .show()
                    }
                }

                swipeWrapper = SwipeRevealLayout(
                    this,
                    p.deviceId,
                    reorderGroup,
                    btnDel,
                    foregroundRow,
                    reorderWidthPx,
                    deleteWidthPx
                ).apply {
                    layoutParams = LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT
                    ).apply {
                        bottomMargin = dp(6)
                    }
                    addView(reorderGroup)
                    addView(btnDel)
                    addView(foregroundRow)
                }
                if (isInitiallyOpenLeft || isInitiallyOpenRight) {
                    openSwipeLayout = swipeWrapper
                }
                peersContainer.addView(swipeWrapper)
            }
        }
    }

    private fun refreshDiscovered() {
        val svc = service ?: return
        val night = isNightMode()
        val list = svc.getDiscoveredDevices()
        if (lastRenderedDiscovered == list && lastRenderedNightMode == night && discoveredContainer.childCount > 0) {
            return
        }
        lastRenderedDiscovered = list

        val cardBgColor = if (night) 0xFF1C1C1E.toInt() else 0xFFF2F2F7.toInt()
        val accentColor = if (night) 0xFF0A84FF.toInt() else 0xFF007AFF.toInt()

        discoveredContainer.removeAllViews()
        if (list.isEmpty()) {
            discoveredContainer.addView(TextView(this).apply {
                text = "暂无未配对设备（跨路由请直接在上方输入 IP 或扫码）"
                textSize = 12f
                alpha = 0.65f
                background = makeRoundedBg(cardBgColor)
                setPadding(dp(10), dp(10), dp(10), dp(10))
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                )
            })
            return
        }

        for (d in list) {
            val row = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                background = makeRoundedBg(cardBgColor)
                setPadding(dp(10), dp(10), dp(10), dp(10))
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                ).apply {
                    bottomMargin = dp(6)
                }
                setOnClickListener {
                    if (svc.getConnectedPeers().isNotEmpty()) {
                        if (!isTempFillOverride) {
                            savedLockedIp = etIp.text.toString()
                            savedLockedCode = etCode.text.toString()
                        }
                        isTempFillOverride = true
                        setConnectionInputsEnabled(true)
                    }
                    val ipText = if (d.port > 0 && d.port != Constants.DEFAULT_PORT) "${d.ip}:${d.port}" else d.ip
                    etIp.setText(ipText)
                    etCode.setText("")
                    etCode.requestFocus()
                    val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
                    imm.showSoftInput(etCode, InputMethodManager.SHOW_IMPLICIT)
                }
            }
            val tvName = TextView(this).apply {
                text = "${d.name} (${d.ip})"
                textSize = 13f
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            }
            val tvFill = TextView(this).apply {
                text = "填入"
                textSize = 12f
                setTextColor(accentColor)
            }
            row.addView(tvName)
            row.addView(tvFill)
            discoveredContainer.addView(row)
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
        val checked = BooleanArray(peers.size) { false }

        lateinit var dlg: AlertDialog
        val updateConfirmButtonState = {
            val hasSelection = checked.any { it }
            dlg.getButton(AlertDialog.BUTTON_POSITIVE)?.apply {
                isEnabled = hasSelection
                alpha = if (hasSelection) 1.0f else 0.45f
            }
        }

        dlg = AlertDialog.Builder(this)
            .setTitle("选择接收设备（当前连接 ${peers.size} 台）")
            .setMultiChoiceItems(names, checked) { _, which, isChecked ->
                checked[which] = isChecked
                updateConfirmButtonState()
            }
            .setNeutralButton("反选", null)
            .setPositiveButton("确认发送") { _, _ ->
                val selected = peers.filterIndexed { idx, _ -> checked[idx] }.map { it.deviceId }
                if (selected.isNotEmpty()) onSingleOrConfirmed(selected)
            }
            .setNegativeButton("取消", null)
            .create()

        dlg.setOnShowListener {
            updateConfirmButtonState()
            dlg.getButton(AlertDialog.BUTTON_NEUTRAL).setOnClickListener {
                val lv = dlg.listView
                for (i in checked.indices) {
                    checked[i] = !checked[i]
                    lv.setItemChecked(i, checked[i])
                }
                updateConfirmButtonState()
            }
        }
        dlg.show()
    }

    // ==================== 全屏等比例相机扫码（支持双指缩放 + 点击对焦 + 系统相册选图） ====================
    private fun startQrScanFlow() {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            showQrScannerDialog(withCamera = true)
        } else {
            cameraPermissionLauncher.launch(Manifest.permission.CAMERA)
        }
    }

    private fun openSystemGalleryPicker() {
        scannerHadCamera = (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED)
        reopenScannerOnGalleryCancel = true
        closeCameraResources()
        activeScannerDialog?.dismiss()
        activeScannerDialog = null
        val pickIntent = Intent(Intent.ACTION_PICK, MediaStore.Images.Media.EXTERNAL_CONTENT_URI).apply {
            type = "image/*"
        }
        try {
            galleryPickerLauncher.launch(pickIntent)
        } catch (_: Exception) {
            try {
                val fallback = Intent(Intent.ACTION_GET_CONTENT).apply { type = "image/*" }
                galleryPickerLauncher.launch(fallback)
            } catch (_: Exception) {
                reopenScannerOnGalleryCancel = false
                showQrScannerDialog(withCamera = scannerHadCamera)
            }
        }
    }

    private fun handleScannedQrText(raw: String) {
        closeCameraResources()
        activeScannerDialog?.dismiss()
        activeScannerDialog = null

        val decoded = QrCodeHelper.decodeEncryptedPayload(raw)
        if (decoded != null) {
            etIp.setText(decoded.ip)
            etCode.setText(decoded.pairCode)
            val label = decoded.deviceName.ifEmpty { decoded.ip }
            appendLog("扫码识别成功：$label (${decoded.ip}:${decoded.port})")
            service?.connectToPeer(decoded.ip, decoded.port, decoded.pairCode, isFreshPair = true)
        } else {
            appendLog("无法识别该二维码：非本程序加密二维码")
        }
    }

    private fun showQrScannerDialog(withCamera: Boolean, initialHint: String? = null) {
        closeCameraResources()
        torchEnabled = false

        val dlg = Dialog(this, android.R.style.Theme_Black_NoTitleBar_Fullscreen)
        val rootFrame = FrameLayout(this).apply {
            setBackgroundColor(Color.BLACK)
        }

        val textureView = TextureView(this).apply {
            keepScreenOn = true
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        }
        if (withCamera) {
            rootFrame.addView(textureView)
        }

        // 中心绿色取景框边框
        val boxDim = (minOf(resources.displayMetrics.widthPixels, resources.displayMetrics.heightPixels) * 0.66f).toInt()
        val frameBox = View(this).apply {
            background = android.graphics.drawable.GradientDrawable().apply {
                setColor(Color.TRANSPARENT)
                setStroke(dp(3), 0xFF34C759.toInt())
                cornerRadius = dp(16).toFloat()
            }
            layoutParams = FrameLayout.LayoutParams(boxDim, boxDim, Gravity.CENTER)
        }
        rootFrame.addView(frameBox)

        // 顶部提示文字
        val tvHint = TextView(this).apply {
            text = initialHint ?: if (withCamera) {
                "将取景框对准 传送门 二维码（支持双指缩放 / 点击屏幕对焦）"
            } else {
                "请点击右下角“从相册选择”选取二维码图片"
            }
            textSize = 13f
            setTextColor(Color.WHITE)
            setBackgroundColor(0x99000000.toInt())
            setPadding(dp(14), dp(8), dp(14), dp(8))
            gravity = Gravity.CENTER
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP or Gravity.CENTER_HORIZONTAL
            ).apply {
                topMargin = dp(28)
                leftMargin = dp(16)
                rightMargin = dp(16)
            }
        }
        rootFrame.addView(tvHint)

        // 底部操作栏：取消 + 手电筒 + 从相册选择（等宽加宽按钮，缩小间距方便按压）
        val bottomBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(14), dp(12), dp(14), dp(32))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM
            )
        }
        val btnCancel = Button(this).apply {
            text = "取消"
            textSize = 14f
            setTextColor(Color.WHITE)
            background = makeRoundedBg(0xBF24262B.toInt(), 0x4DFFFFFF.toInt(), radiusDp = 10)
            stateListAnimator = null
            elevation = 0f
            minWidth = 0
            minimumWidth = 0
            minHeight = 0
            minimumHeight = 0
            setPadding(dp(8), 0, dp(8), 0)
            layoutParams = LinearLayout.LayoutParams(0, dp(42), 1f)
            setOnClickListener { dlg.dismiss() }
        }
        val btnTorch = Button(this).apply {
            text = "手电筒"
            textSize = 14f
            setTextColor(Color.WHITE)
            background = makeRoundedBg(0xBF24262B.toInt(), 0x4DFFFFFF.toInt(), radiusDp = 10)
            stateListAnimator = null
            elevation = 0f
            minWidth = 0
            minimumWidth = 0
            minHeight = 0
            minimumHeight = 0
            setPadding(dp(8), 0, dp(8), 0)
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(0, dp(42), 1f).apply {
                leftMargin = dp(10)
            }
        }
        val btnGallery = Button(this).apply {
            text = "从相册选择"
            textSize = 14f
            setTextColor(Color.WHITE)
            background = makeRoundedBg(0xBF24262B.toInt(), 0x4DFFFFFF.toInt(), radiusDp = 10)
            stateListAnimator = null
            elevation = 0f
            minWidth = 0
            minimumWidth = 0
            minHeight = 0
            minimumHeight = 0
            setPadding(dp(8), 0, dp(8), 0)
            layoutParams = LinearLayout.LayoutParams(0, dp(42), 1f).apply {
                leftMargin = dp(10)
            }
            setOnClickListener { openSystemGalleryPicker() }
        }
        bottomBar.addView(btnCancel)
        bottomBar.addView(btnTorch)
        bottomBar.addView(btnGallery)
        rootFrame.addView(bottomBar)

        if (withCamera) {
            textureView.surfaceTextureListener = object : TextureView.SurfaceTextureListener {
                override fun onSurfaceTextureAvailable(st: SurfaceTexture, width: Int, height: Int) {
                    openBackCameraWithAspectFit(textureView, st, width, height, btnTorch)
                }
                override fun onSurfaceTextureSizeChanged(st: SurfaceTexture, w: Int, h: Int) {}
                override fun onSurfaceTextureDestroyed(st: SurfaceTexture): Boolean {
                    closeCameraResources()
                    return true
                }
                override fun onSurfaceTextureUpdated(st: SurfaceTexture) {}
            }
        }

        dlg.setOnDismissListener {
            closeCameraResources()
            activeScannerDialog = null
        }
        dlg.setContentView(rootFrame)
        dlg.window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        activeScannerDialog = dlg
        dlg.show()
    }

    @SuppressLint("MissingPermission")
    private fun openBackCameraWithAspectFit(
        textureView: TextureView,
        surfaceTexture: SurfaceTexture,
        viewW: Int,
        viewH: Int,
        btnTorch: Button
    ) {
        try {
            val cm = getSystemService(Context.CAMERA_SERVICE) as CameraManager
            val camId = cm.cameraIdList.firstOrNull { id ->
                cm.getCameraCharacteristics(id).get(CameraCharacteristics.LENS_FACING) == CameraCharacteristics.LENS_FACING_BACK
            } ?: cm.cameraIdList.firstOrNull() ?: return

            val chars = cm.getCameraCharacteristics(camId)
            val sensorOrientation = chars.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 90
            val activeArray = chars.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE)
            val maxZoom = (chars.get(CameraCharacteristics.SCALER_AVAILABLE_MAX_DIGITAL_ZOOM) ?: 1f).coerceIn(1f, 6f)
            val hasFlash = chars.get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true
            val maxAfRegions = chars.get(CameraCharacteristics.CONTROL_MAX_REGIONS_AF) ?: 0
            val maxAeRegions = chars.get(CameraCharacteristics.CONTROL_MAX_REGIONS_AE) ?: 0

            val map = chars.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
            val choices = map?.getOutputSizes(SurfaceTexture::class.java).orEmpty()
            // 选取接近 1280x960 或 1280x720 的高清预览尺寸
            val bestSize = choices.filter { it.width in 960..1600 && it.height in 720..1200 }
                .minByOrNull { kotlin.math.abs(it.width * it.height - 1280 * 960) }
                ?: choices.firstOrNull()
                ?: android.util.Size(1280, 720)

            // 计算等比例 CenterCrop 矩阵，彻底解决左右拉伸变形
            val matrix = Matrix()
            val rotated = (sensorOrientation == 90 || sensorOrientation == 270)
            val bufW = if (rotated) bestSize.height.toFloat() else bestSize.width.toFloat()
            val bufH = if (rotated) bestSize.width.toFloat() else bestSize.height.toFloat()
            val scale = maxOf(viewW / bufW, viewH / bufH)
            val scaleX = (bufW * scale) / viewW
            val scaleY = (bufH * scale) / viewH
            matrix.setScale(scaleX, scaleY, viewW / 2f, viewH / 2f)
            textureView.setTransform(matrix)

            val thread = HandlerThread("MFilesQrCam").apply { start() }
            cameraThread = thread
            val handler = Handler(thread.looper)

            val handled = AtomicBoolean(false)
            val reader = ImageReader.newInstance(bestSize.width, bestSize.height, ImageFormat.YUV_420_888, 2)
            activeImageReader = reader

            reader.setOnImageAvailableListener({ r ->
                val img = r.acquireLatestImage() ?: return@setOnImageAvailableListener
                try {
                    if (handled.get()) return@setOnImageAvailableListener
                    val yPlane = img.planes[0]
                    val yBuf = yPlane.buffer
                    val rowStride = yPlane.rowStride
                    val pixelStride = yPlane.pixelStride
                    val w = img.width
                    val h = img.height
                    val pixels = IntArray(w * h)
                    for (row in 0 until h) {
                        val rowOffset = row * rowStride
                        for (col in 0 until w) {
                            val idx = rowOffset + col * pixelStride
                            if (idx < yBuf.limit()) {
                                val yVal = yBuf.get(idx).toInt() and 0xFF
                                pixels[row * w + col] = (0xFF shl 24) or (yVal shl 16) or (yVal shl 8) or yVal
                            }
                        }
                    }
                    val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
                    bmp.setPixels(pixels, 0, w, 0, 0, w, h)
                    val decodedText = QrCodeHelper.decodeFromBitmap(bmp)
                    if (decodedText != null && handled.compareAndSet(false, true)) {
                        runOnUiThread { handleScannedQrText(decodedText) }
                    }
                } catch (_: Exception) {
                } finally {
                    img.close()
                }
            }, handler)

            surfaceTexture.setDefaultBufferSize(bestSize.width, bestSize.height)
            val previewSurface = Surface(surfaceTexture)

            cm.openCamera(camId, object : CameraDevice.StateCallback() {
                override fun onOpened(camera: CameraDevice) {
                    activeCameraDevice = camera
                    try {
                        val reqBuilder = camera.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW).apply {
                            addTarget(previewSurface)
                            addTarget(reader.surface)
                            set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE)
                        }
                        camera.createCaptureSession(listOf(previewSurface, reader.surface),
                            object : CameraCaptureSession.StateCallback() {
                                override fun onConfigured(session: CameraCaptureSession) {
                                    activeCaptureSession = session
                                    try {
                                        session.setRepeatingRequest(reqBuilder.build(), null, handler)
                                    } catch (_: Exception) {}

                                    runOnUiThread {
                                        btnTorch.visibility = if (hasFlash) View.VISIBLE else View.GONE
                                        btnTorch.setOnClickListener {
                                            torchEnabled = !torchEnabled
                                            btnTorch.text = if (torchEnabled) "关灯" else "手电筒"
                                            reqBuilder.set(
                                                CaptureRequest.FLASH_MODE,
                                                if (torchEnabled) CameraMetadata.FLASH_MODE_TORCH else CameraMetadata.FLASH_MODE_OFF
                                            )
                                            try {
                                                session.setRepeatingRequest(reqBuilder.build(), null, handler)
                                            } catch (_: Exception) {}
                                        }
                                    }

                                    // 绑定双指缩放与点击重新对焦
                                    var currentZoom = 1.0f
                                    var currentCrop: Rect? = activeArray

                                    val scaleDetector = ScaleGestureDetector(this@MainActivity,
                                        object : ScaleGestureDetector.SimpleOnScaleGestureListener() {
                                            override fun onScale(detector: ScaleGestureDetector): Boolean {
                                                if (activeArray == null || maxZoom <= 1f) return false
                                                currentZoom = (currentZoom * detector.scaleFactor).coerceIn(1.0f, maxZoom)
                                                val cropW = (activeArray.width() / currentZoom).toInt()
                                                val cropH = (activeArray.height() / currentZoom).toInt()
                                                val left = (activeArray.width() - cropW) / 2
                                                val top = (activeArray.height() - cropH) / 2
                                                val rect = Rect(left, top, left + cropW, top + cropH)
                                                currentCrop = rect
                                                reqBuilder.set(CaptureRequest.SCALER_CROP_REGION, rect)
                                                try {
                                                    session.setRepeatingRequest(reqBuilder.build(), null, handler)
                                                } catch (_: Exception) {}
                                                return true
                                            }
                                        })

                                    val tapDetector = GestureDetector(this@MainActivity,
                                        object : GestureDetector.SimpleOnGestureListener() {
                                            override fun onSingleTapUp(e: MotionEvent): Boolean {
                                                val crop = currentCrop ?: return false
                                                // 将屏幕点击坐标还原为裁切后的预览归一化坐标
                                                val nx = (((e.x - viewW / 2f) / scaleX + viewW / 2f) / viewW).coerceIn(0f, 1f)
                                                val ny = (((e.y - viewH / 2f) / scaleY + viewH / 2f) / viewH).coerceIn(0f, 1f)
                                                val (sx, sy) = when (sensorOrientation) {
                                                    90 -> Pair(ny, 1f - nx)
                                                    270 -> Pair(1f - ny, nx)
                                                    180 -> Pair(1f - nx, 1f - ny)
                                                    else -> Pair(nx, ny)
                                                }
                                                val cx = crop.left + (sx * crop.width()).toInt()
                                                val cy = crop.top + (sy * crop.height()).toInt()
                                                val half = (minOf(crop.width(), crop.height()) * 0.08f).toInt().coerceAtLeast(60)
                                                val focusRect = Rect(
                                                    (cx - half).coerceIn(crop.left, crop.right - 1),
                                                    (cy - half).coerceIn(crop.top, crop.bottom - 1),
                                                    (cx + half).coerceIn(crop.left + 1, crop.right),
                                                    (cy + half).coerceIn(crop.top + 1, crop.bottom)
                                                )
                                                val meterRegion = android.hardware.camera2.params.MeteringRectangle(
                                                    focusRect,
                                                    android.hardware.camera2.params.MeteringRectangle.METERING_WEIGHT_MAX
                                                )
                                                try {
                                                    // 先取消上一次 AF 锁定，再设置新对焦区域并触发单次精准对焦
                                                    reqBuilder.set(CaptureRequest.CONTROL_AF_TRIGGER, CameraMetadata.CONTROL_AF_TRIGGER_CANCEL)
                                                    session.capture(reqBuilder.build(), null, handler)

                                                    if (maxAfRegions > 0) {
                                                        reqBuilder.set(CaptureRequest.CONTROL_AF_REGIONS, arrayOf(meterRegion))
                                                    }
                                                    if (maxAeRegions > 0) {
                                                        reqBuilder.set(CaptureRequest.CONTROL_AE_REGIONS, arrayOf(meterRegion))
                                                    }
                                                    reqBuilder.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_AUTO)
                                                    reqBuilder.set(CaptureRequest.CONTROL_AF_TRIGGER, CameraMetadata.CONTROL_AF_TRIGGER_START)
                                                    session.capture(reqBuilder.build(), null, handler)

                                                    reqBuilder.set(CaptureRequest.CONTROL_AF_TRIGGER, CameraMetadata.CONTROL_AF_TRIGGER_IDLE)
                                                    session.setRepeatingRequest(reqBuilder.build(), null, handler)
                                                } catch (_: Exception) {}
                                                return true
                                            }
                                        })

                                    textureView.setOnTouchListener { _, event ->
                                        scaleDetector.onTouchEvent(event)
                                        tapDetector.onTouchEvent(event)
                                        true
                                    }
                                }
                                override fun onConfigureFailed(session: CameraCaptureSession) {}
                            }, handler)
                    } catch (_: Exception) {}
                }
                override fun onDisconnected(camera: CameraDevice) { camera.close() }
                override fun onError(camera: CameraDevice, error: Int) { camera.close() }
            }, handler)
        } catch (_: Exception) {}
    }

    private fun closeCameraResources() {
        try { activeCaptureSession?.close() } catch (_: Exception) {}
        activeCaptureSession = null
        try { activeCameraDevice?.close() } catch (_: Exception) {}
        activeCameraDevice = null
        try { activeImageReader?.close() } catch (_: Exception) {}
        activeImageReader = null
        try { cameraThread?.quitSafely() } catch (_: Exception) {}
        cameraThread = null
    }

    private fun showAboutDialog() {
        val night = isNightMode()
        val cardBg = if (night) 0xFF1C1C1E.toInt() else 0xFFFFFFFF.toInt()
        val primaryText = if (night) Color.WHITE else Color.BLACK
        val secondaryText = if (night) 0xFFAEAEB2.toInt() else 0xFF6E6E73.toInt()
        val accentColor = if (night) 0xFF0A84FF.toInt() else 0xFF007AFF.toInt()
        val projectUrl = "https://github.com/softmgr/MFiles-Public"
        val dlgWidth = (resources.displayMetrics.widthPixels * 0.88f).toInt().coerceIn(dp(330), dp(400))

        val dlg = Dialog(this)
        dlg.requestWindowFeature(Window.FEATURE_NO_TITLE)

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            background = makeRoundedBg(cardBg, radiusDp = 16)
            setPadding(dp(16), dp(24), dp(16), dp(20))
            layoutParams = ViewGroup.LayoutParams(dlgWidth, ViewGroup.LayoutParams.WRAP_CONTENT)
        }

        val ivLogo = ImageView(this).apply {
            setImageResource(R.mipmap.mfiles)
            layoutParams = LinearLayout.LayoutParams(dp(76), dp(76)).apply {
                bottomMargin = dp(12)
            }
        }

        val tvName = TextView(this).apply {
            text = Constants.APP_NAME
            textSize = 19f
            setTypeface(null, Typeface.BOLD)
            setTextColor(primaryText)
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT)
        }

        val tvVer = TextView(this).apply {
            text = "版本：${BuildConfig.VERSION_NAME}"
            textSize = 13.5f
            setTextColor(secondaryText)
            gravity = Gravity.CENTER
            setPadding(0, dp(6), 0, dp(2))
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT)
        }

        val tvAuthor = TextView(this).apply {
            text = "作者：${Constants.APP_AUTHOR}"
            textSize = 13.5f
            setTextColor(secondaryText)
            gravity = Gravity.CENTER
            setPadding(0, 0, 0, dp(8))
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT)
        }

        val tvRepoUrl = TextView(this).apply {
            text = projectUrl
            textSize = 12.5f
            isSingleLine = true
            maxLines = 1
            setTextColor(accentColor)
            paintFlags = paintFlags or Paint.UNDERLINE_TEXT_FLAG
            gravity = Gravity.CENTER
            setPadding(0, dp(2), 0, dp(4))
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT)
            setOnClickListener {
                try {
                    startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(projectUrl)))
                } catch (_: Exception) {}
            }
        }

        val tvCopyright = TextView(this).apply {
            text = "Copyright © 2026 softmgr. All rights reserved."
            textSize = 11f
            isSingleLine = true
            maxLines = 1
            setTextColor(secondaryText)
            gravity = Gravity.CENTER
            setPadding(0, 0, 0, dp(14))
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT)
        }

        val btnCheck = Button(this).apply {
            text = "检查更新"
            textSize = 14f
            setTextColor(Color.WHITE)
            background = makeRoundedBg(accentColor, radiusDp = 8)
            stateListAnimator = null
            layoutParams = LinearLayout.LayoutParams(dp(200), dp(40)).apply {
                bottomMargin = dp(8)
            }
        }

        val btnClose = Button(this).apply {
            text = "关闭"
            textSize = 13.5f
            setTextColor(secondaryText)
            background = makeRoundedBg(if (night) 0xFF2C2C2E.toInt() else 0xFFF2F2F7.toInt(), radiusDp = 8)
            stateListAnimator = null
            layoutParams = LinearLayout.LayoutParams(dp(200), dp(36))
            setOnClickListener { dlg.dismiss() }
        }

        val tvStatus = TextView(this).apply {
            textSize = 12.5f
            setTextColor(secondaryText)
            gravity = Gravity.CENTER
            visibility = View.GONE
            setPadding(0, dp(12), 0, 0)
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT)
        }

        btnCheck.setOnClickListener {
            btnCheck.isEnabled = false
            btnCheck.text = "正在检查更新..."
            tvStatus.visibility = View.GONE

            Thread {
                try {
                    val url = java.net.URL("https://api.github.com/repos/${Constants.GITHUB_REPO}/releases/latest")
                    val conn = (url.openConnection() as java.net.HttpURLConnection).apply {
                        requestMethod = "GET"
                        connectTimeout = 8000
                        readTimeout = 8000
                        setRequestProperty("Accept", "application/vnd.github+json")
                    }
                    val code = conn.responseCode
                    if (code != 200) {
                        runOnUiThread {
                            btnCheck.isEnabled = true
                            btnCheck.text = "检查更新"
                            tvStatus.text = "检查更新失败（HTTP $code）"
                            tvStatus.visibility = View.VISIBLE
                        }
                        return@Thread
                    }
                    val body = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
                    val json = org.json.JSONObject(body)
                    val tagName = json.optString("tag_name", "").trim()
                    val htmlUrl = json.optString("html_url", "https://github.com/${Constants.GITHUB_REPO}/releases")
                    val hasNew = isRemoteVersionNewer(tagName, BuildConfig.VERSION_NAME)

                    runOnUiThread {
                        btnCheck.isEnabled = true
                        btnCheck.text = "检查更新"
                        if (hasNew) {
                            tvStatus.text = "发现新版本：$tagName"
                            tvStatus.visibility = View.VISIBLE
                            AlertDialog.Builder(this@MainActivity)
                                .setTitle("发现新版本 $tagName")
                                .setMessage("当前版本：${BuildConfig.VERSION_NAME}\n是否立即前往更新页面下载？")
                                .setPositiveButton("立即前往") { _, _ ->
                                    try {
                                        startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(htmlUrl)))
                                    } catch (_: Exception) {}
                                }
                                .setNegativeButton("稍后再说", null)
                                .show()
                        } else {
                            tvStatus.text = "已是最新版"
                            tvStatus.visibility = View.VISIBLE
                        }
                    }
                } catch (e: Exception) {
                    runOnUiThread {
                        btnCheck.isEnabled = true
                        btnCheck.text = "检查更新"
                        tvStatus.text = "检查更新失败：${e.message}"
                        tvStatus.visibility = View.VISIBLE
                    }
                }
            }.start()
        }

        root.addView(ivLogo)
        root.addView(tvName)
        root.addView(tvVer)
        root.addView(tvAuthor)
        root.addView(tvRepoUrl)
        root.addView(tvCopyright)
        root.addView(btnCheck)
        root.addView(btnClose)
        root.addView(tvStatus)

        dlg.setContentView(root)
        dlg.window?.setBackgroundDrawable(android.graphics.drawable.ColorDrawable(Color.TRANSPARENT))
        dlg.show()
        dlg.window?.setLayout(dlgWidth, ViewGroup.LayoutParams.WRAP_CONTENT)
    }

    private fun isRemoteVersionNewer(remote: String, local: String): Boolean {
        fun parse(v: String): List<Int> {
            var s = v.trim().removePrefix("v").removePrefix("V")
            val dash = s.indexOf('-')
            if (dash >= 0) s = s.substring(0, dash)
            return s.split('.').mapNotNull { it.toIntOrNull() }
        }
        val r = parse(remote).toMutableList()
        val l = parse(local).toMutableList()
        val n = maxOf(r.size, l.size)
        while (r.size < n) r.add(0)
        while (l.size < n) l.add(0)
        for (i in 0 until n) {
            if (r[i] > l[i]) return true
            if (r[i] < l[i]) return false
        }
        return false
    }
}
