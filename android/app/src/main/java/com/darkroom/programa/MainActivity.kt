package com.darkroom.programa

import android.app.Application
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material.icons.filled.Layers
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.viewModelScope
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.store.CompanionUiState
import com.darkroom.programa.store.ConnectionState
import com.darkroom.programa.store.EncryptedCompanionKeystore
import com.darkroom.programa.transport.IrohCompanionClient
import com.darkroom.programa.transport.IrohNativeBackend
import com.darkroom.programa.ui.NewWorkspaceSheet
import com.darkroom.programa.ui.PairMacScreen
import com.darkroom.programa.ui.SettingsScreen
import com.darkroom.programa.ui.UltronScreen
import com.darkroom.programa.ui.WorkspaceDetailScreen
import com.darkroom.programa.ui.WorkspaceDetailTab
import com.darkroom.programa.ui.WorkspacesScreen
import com.darkroom.programa.ui.theme.ProgramaTheme
import com.darkroom.programa.wire.WorkspaceIssue
import kotlinx.coroutines.launch

class CompanionViewModel(application: Application) : AndroidViewModel(application) {
    private val keystore = EncryptedCompanionKeystore(application)
    private val client = IrohCompanionClient(keystore, IrohNativeBackend(application))
    val store = CompanionStore(client, keystore, viewModelScope)

    init {
        viewModelScope.launch { store.launch() }
    }

    override fun onCleared() {
        store.close()
        super.onCleared()
    }

    fun pairFromDeepLink(code: String, deviceName: String) {
        viewModelScope.launch { store.pair(code, deviceName) }
    }
}

private enum class CompanionTab { WORKSPACES, ULTRON }

private enum class ConnectionBucket { LOADING, UNPAIRED, CONNECTED }

private sealed interface CompanionRoute {
    data class WorkspaceDetail(
        val workspaceID: String,
        val initialSurfaceID: String?,
        val initialTab: WorkspaceDetailTab
    ) : CompanionRoute

    data object Settings : CompanionRoute
}

private sealed interface DeepLink {
    data class Pair(val code: String) : DeepLink
    data class Workspace(val workspaceID: String, val surfaceID: String?) : DeepLink
}

private fun parseDeepLink(uri: Uri?): DeepLink? {
    if (uri == null || uri.scheme != "programa") return null
    return when (uri.host) {
        "pair" -> DeepLink.Pair(IrohCompanionClient.normalizePairingCode(uri.toString()))
        "workspace" -> {
            val workspaceID = uri.pathSegments.firstOrNull()?.trim()?.takeIf { it.isNotEmpty() }
                ?: uri.getQueryParameter("id")?.trim()?.takeIf { it.isNotEmpty() }
                ?: return null
            DeepLink.Workspace(workspaceID, uri.getQueryParameter("surface")?.trim()?.takeIf { it.isNotEmpty() })
        }
        else -> null
    }
}

/** Whether the first refresh after connecting has settled, so a deep link can be resolved against its result. */
private val CompanionUiState.workspacesSettled: Boolean
    get() = workspaceSnapshot != null || workspaceIssue != null || connection is ConnectionState.Offline ||
        (!supportsWorkspaces && (globalSnapshot != null || globalIssue != null))

class MainActivity : ComponentActivity() {
    private val viewModel: CompanionViewModel by viewModels()
    private var pendingDeepLink by mutableStateOf<DeepLink?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        if (savedInstanceState == null) {
            parseDeepLink(intent?.data)?.let { pendingDeepLink = it }
        }
        setContent {
            ProgramaTheme {
                ProgramaCompanionRoot(
                    viewModel = viewModel,
                    store = viewModel.store,
                    pendingDeepLink = pendingDeepLink,
                    onConsumeDeepLink = { pendingDeepLink = null }
                )
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        parseDeepLink(intent.data)?.let { pendingDeepLink = it }
    }
}

@Composable
private fun ProgramaCompanionRoot(
    viewModel: CompanionViewModel,
    store: CompanionStore,
    pendingDeepLink: DeepLink?,
    onConsumeDeepLink: () -> Unit
) {
    val uiState by store.state.collectAsState()
    val scope = rememberCoroutineScope()
    val lifecycleOwner = LocalLifecycleOwner.current
    val context = LocalContext.current
    val appVersion = remember(context) { resolveAppVersion(context) }

    var selectedTab by remember { mutableStateOf(CompanionTab.WORKSPACES) }
    val backStack = remember { mutableStateListOf<CompanionRoute>() }
    var showNewWorkspace by remember { mutableStateOf(false) }
    var showForgetDialog by remember { mutableStateOf(false) }
    var pendingPairConfirmation by remember { mutableStateOf<String?>(null) }

    fun openWorkspace(workspaceID: String, surfaceID: String?, tab: WorkspaceDetailTab = WorkspaceDetailTab.TERMINAL) {
        backStack.add(CompanionRoute.WorkspaceDetail(workspaceID, surfaceID, tab))
    }

    DisposableEffect(lifecycleOwner, store) {
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_START -> store.onForeground()
                Lifecycle.Event.ON_STOP -> scope.launch { store.suspendTransport() }
                else -> Unit
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    // Turning off workspace access on the computer closes what the phone had open.
    LaunchedEffect(uiState.workspaceIssue, uiState.canCreateWorkspaces) {
        if (uiState.workspaceIssue == WorkspaceIssue.DISABLED) {
            backStack.removeAll { it is CompanionRoute.WorkspaceDetail }
        }
        if (!uiState.canCreateWorkspaces) showNewWorkspace = false
    }

    LaunchedEffect(pendingDeepLink, uiState.connection, uiState.workspacesSettled) {
        val link = pendingDeepLink ?: return@LaunchedEffect
        val connected = uiState.connection is ConnectionState.Online || uiState.connection is ConnectionState.Offline
        when (link) {
            is DeepLink.Pair -> when {
                uiState.connection is ConnectionState.Unpaired -> {
                    onConsumeDeepLink()
                    pendingPairConfirmation = link.code
                }
                connected -> {
                    onConsumeDeepLink()
                    backStack.clear()
                    backStack.add(CompanionRoute.Settings)
                }
            }
            is DeepLink.Workspace -> {
                if (!connected || !uiState.workspacesSettled) return@LaunchedEffect
                onConsumeDeepLink()
                selectedTab = CompanionTab.WORKSPACES
                backStack.clear()
                if (!uiState.canViewWorkspaces) return@LaunchedEffect
                val workspace = uiState.workspaceSnapshot?.workspaces?.firstOrNull {
                    it.id.equals(link.workspaceID, ignoreCase = true)
                }
                val surfaceID = link.surfaceID?.let { requested ->
                    workspace?.surfaces?.firstOrNull { it.id.equals(requested, ignoreCase = true) }?.id ?: requested
                }
                openWorkspace(workspace?.id ?: link.workspaceID, surfaceID)
            }
        }
    }

    BackHandler(enabled = backStack.isNotEmpty()) { backStack.removeAt(backStack.lastIndex) }

    val connectionBucket = when (uiState.connection) {
        ConnectionState.Loading, ConnectionState.Forgetting -> ConnectionBucket.LOADING
        is ConnectionState.Unpaired, ConnectionState.Pairing -> ConnectionBucket.UNPAIRED
        is ConnectionState.Online, is ConnectionState.Offline -> ConnectionBucket.CONNECTED
    }

    AnimatedContent(
        targetState = connectionBucket,
        transitionSpec = { fadeIn(tween(200)) togetherWith fadeOut(tween(180)) },
        label = "connection-state"
    ) { bucket ->
        when (bucket) {
            ConnectionBucket.LOADING -> Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                CircularProgressIndicator()
            }
            ConnectionBucket.UNPAIRED -> PairMacScreen(store = store, connection = uiState.connection)
            ConnectionBucket.CONNECTED -> {
                val mac = uiState.connection.mac ?: return@AnimatedContent
                when (val route = backStack.lastOrNull()) {
                    is CompanionRoute.WorkspaceDetail -> key(route) {
                        WorkspaceDetailScreen(
                            store = store,
                            uiState = uiState,
                            workspaceID = route.workspaceID,
                            initialSurfaceID = route.initialSurfaceID,
                            initialTab = route.initialTab,
                            onBack = { backStack.remove(route) }
                        )
                    }
                    CompanionRoute.Settings -> SettingsScreen(
                        store = store,
                        uiState = uiState,
                        mac = mac,
                        appVersion = appVersion,
                        onBack = { backStack.remove(CompanionRoute.Settings) },
                        onForgetComputer = { showForgetDialog = true }
                    )
                    null -> {
                        // Without Global Chat on the host, Workspaces is the only root: no Ultron tab to land on.
                        val tab = if (uiState.canUseGlobalChat) selectedTab else CompanionTab.WORKSPACES
                        Scaffold(
                            bottomBar = {
                                if (uiState.canUseGlobalChat) {
                                    RootNavigationBar(
                                        selected = tab,
                                        attentionCount = uiState.attentionCount,
                                        onSelect = { selectedTab = it }
                                    )
                                }
                            }
                        ) { innerPadding ->
                            Box(modifier = Modifier.padding(bottom = innerPadding.calculateBottomPadding())) {
                                when (tab) {
                                    CompanionTab.WORKSPACES -> WorkspacesScreen(
                                        store = store,
                                        uiState = uiState,
                                        onOpenWorkspace = ::openWorkspace,
                                        onNewWorkspace = { showNewWorkspace = true },
                                        onOpenSettings = { backStack.add(CompanionRoute.Settings) }
                                    )
                                    // Discard dialogs, drafts and their coroutines when Global access ends.
                                    CompanionTab.ULTRON -> key(uiState.globalSnapshot != null) {
                                        UltronScreen(
                                            store = store,
                                            uiState = uiState,
                                            mac = mac,
                                            onOpenWorkspace = { workspaceID, surfaceID -> openWorkspace(workspaceID, surfaceID) },
                                            onOpenWorkspaces = { selectedTab = CompanionTab.WORKSPACES },
                                            onOpenSettings = { backStack.add(CompanionRoute.Settings) },
                                            onForgetMac = { showForgetDialog = true }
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

    if (showNewWorkspace && uiState.canCreateWorkspaces) {
        NewWorkspaceSheet(
            store = store,
            uiState = uiState,
            onDismiss = { showNewWorkspace = false },
            onCreated = { workspaceID ->
                showNewWorkspace = false
                selectedTab = CompanionTab.WORKSPACES
                openWorkspace(workspaceID, null)
            }
        )
    }

    pendingPairConfirmation?.let { pendingCode ->
        AlertDialog(
            onDismissRequest = { pendingPairConfirmation = null },
            title = { Text("Pair with This Computer?") },
            text = { Text("Only connect if you opened this pairing link from your own computer.") },
            confirmButton = {
                TextButton(onClick = {
                    pendingPairConfirmation = null
                    viewModel.pairFromDeepLink(pendingCode, Build.MODEL.ifBlank { "Android" })
                }) { Text("Connect") }
            },
            dismissButton = { TextButton(onClick = { pendingPairConfirmation = null }) { Text("Cancel") } }
        )
    }

    if (showForgetDialog) {
        AlertDialog(
            onDismissRequest = { showForgetDialog = false },
            title = { Text("Forget This Computer?") },
            text = { Text("Workspaces stay on the computer. You can pair with it again any time.") },
            confirmButton = {
                Button(
                    onClick = {
                        showForgetDialog = false
                        backStack.clear()
                        scope.launch { store.forgetMac() }
                    },
                    colors = ButtonDefaults.buttonColors(
                        containerColor = MaterialTheme.colorScheme.error,
                        contentColor = MaterialTheme.colorScheme.onError
                    )
                ) { Text("Forget Computer") }
            },
            dismissButton = { TextButton(onClick = { showForgetDialog = false }) { Text("Cancel") } }
        )
    }
}

@Composable
private fun RootNavigationBar(selected: CompanionTab, attentionCount: Int, onSelect: (CompanionTab) -> Unit) {
    NavigationBar {
        NavigationBarItem(
            selected = selected == CompanionTab.WORKSPACES,
            onClick = { onSelect(CompanionTab.WORKSPACES) },
            icon = {
                BadgedBox(badge = { if (attentionCount > 0) Badge { Text(attentionCount.toString()) } }) {
                    Icon(Icons.Default.Layers, contentDescription = null)
                }
            },
            label = { Text("Workspaces") }
        )
        NavigationBarItem(
            selected = selected == CompanionTab.ULTRON,
            onClick = { onSelect(CompanionTab.ULTRON) },
            icon = { Icon(Icons.Default.AutoAwesome, contentDescription = null) },
            label = { Text("Ultron") }
        )
    }
}

private fun resolveAppVersion(context: Context): String = runCatching {
    val packageInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        context.packageManager.getPackageInfo(context.packageName, PackageManager.PackageInfoFlags.of(0))
    } else {
        @Suppress("DEPRECATION")
        context.packageManager.getPackageInfo(context.packageName, 0)
    }
    "${packageInfo.versionName ?: "0.1.0"} (${packageInfo.longVersionCode})"
}.getOrDefault("0.1.0")
