package com.darkroom.programa

import android.app.Application
import android.content.Intent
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
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.viewModelScope
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.store.ConnectionState
import com.darkroom.programa.store.EncryptedCompanionKeystore
import com.darkroom.programa.transport.IrohCompanionClient
import com.darkroom.programa.transport.IrohNativeBackend
import com.darkroom.programa.ui.DiffScreen
import com.darkroom.programa.ui.DirectTaskLauncherSheet
import com.darkroom.programa.ui.LiveTerminalScreen
import com.darkroom.programa.ui.PairMacScreen
import com.darkroom.programa.ui.SettingsScreen
import com.darkroom.programa.ui.UltronScreen
import com.darkroom.programa.ui.WorkspaceFocusScreen
import com.darkroom.programa.ui.WorkspacesScreen
import com.darkroom.programa.ui.theme.ProgramaTheme
import com.darkroom.programa.wire.GlobalChatIssue
import kotlinx.coroutines.launch

class CompanionViewModel(application: Application) : AndroidViewModel(application) {
    private val keystore = EncryptedCompanionKeystore(application)
    private val client = IrohCompanionClient(keystore, IrohNativeBackend(application))
    val store = CompanionStore(client, keystore, viewModelScope)

    init {
        viewModelScope.launch {
            store.launch()
        }
    }

    override fun onCleared() {
        store.close()
        super.onCleared()
    }

    fun pairFromDeepLink(code: String, deviceName: String) {
        viewModelScope.launch {
            store.pair(code, deviceName)
        }
    }

    fun forgetMac() {
        viewModelScope.launch {
            store.forgetMac()
        }
    }
}

private enum class CompanionTab {
    WORKSPACES,
    ULTRON
}

private enum class ConnectionBucket {
    LOADING,
    UNPAIRED,
    CONNECTED
}

private sealed interface CompanionRoute {
    data class WorkspaceFocus(val workspaceID: String, val initialSurfaceID: String?) : CompanionRoute
    data class LiveTerminal(val workspaceID: String, val surfaceID: String?) : CompanionRoute
    data class Diff(val workspaceID: String, val surfaceID: String) : CompanionRoute
    data object Settings : CompanionRoute
}

private sealed interface DeepLink {
    data class Pair(val code: String) : DeepLink
    data class Workspace(val workspaceID: String, val surfaceID: String?) : DeepLink
}

private fun parseDeepLink(uri: Uri?): DeepLink? {
    if (uri == null || uri.scheme != "programa") return null
    return when (uri.host) {
        "pair" -> {
            val normalizedCode = IrohCompanionClient.normalizePairingCode(uri.toString())
            DeepLink.Pair(normalizedCode)
        }
        "workspace" -> {
            val workspaceID = uri.pathSegments.firstOrNull()?.trim()?.takeIf { it.isNotEmpty() }
                ?: uri.getQueryParameter("id")?.trim()?.takeIf { it.isNotEmpty() }
                ?: return null
            val surfaceID = uri.getQueryParameter("surface")?.trim()?.takeIf { it.isNotEmpty() }
            DeepLink.Workspace(workspaceID = workspaceID, surfaceID = surfaceID)
        }
        else -> null
    }
}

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

    var selectedTab by remember { mutableStateOf(CompanionTab.WORKSPACES) }
    val backStack = remember { mutableStateListOf<CompanionRoute>() }
    var showTaskLauncher by remember { mutableStateOf(false) }
    var showForgetDialog by remember { mutableStateOf(false) }
    var pendingPairConfirmation by remember { mutableStateOf<String?>(null) }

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

    LaunchedEffect(uiState.globalIssue, uiState.canLaunchTask) {
        if (uiState.globalIssue == GlobalChatIssue.DISABLED) {
            backStack.removeAll { it != CompanionRoute.Settings }
        }
        if (!uiState.canLaunchTask) showTaskLauncher = false
    }

    LaunchedEffect(pendingDeepLink, uiState.connection) {
        val link = pendingDeepLink ?: return@LaunchedEffect
        when (link) {
            is DeepLink.Pair -> {
                if (uiState.connection is ConnectionState.Unpaired) {
                    onConsumeDeepLink()
                    pendingPairConfirmation = link.code
                } else if (uiState.connection is ConnectionState.Online || uiState.connection is ConnectionState.Offline) {
                    onConsumeDeepLink()
                    backStack.clear()
                    backStack.add(CompanionRoute.Settings)
                }
            }
            is DeepLink.Workspace -> {
                if (uiState.connection is ConnectionState.Online || uiState.connection is ConnectionState.Offline) {
                    onConsumeDeepLink()
                    selectedTab = CompanionTab.WORKSPACES
                    backStack.clear()
                    if (uiState.globalIssue == GlobalChatIssue.DISABLED) return@LaunchedEffect
                    val matchedWorkspace = uiState.globalSnapshot?.workspaces?.firstOrNull {
                        it.id.equals(link.workspaceID, ignoreCase = true)
                    }
                    val resolvedWorkspaceID = matchedWorkspace?.id ?: link.workspaceID
                    val resolvedSurfaceID = link.surfaceID?.let { requestedSurface ->
                        matchedWorkspace?.surfaces?.firstOrNull {
                            it.id.equals(requestedSurface, ignoreCase = true)
                        }?.id ?: requestedSurface
                    }
                    backStack.add(
                        CompanionRoute.WorkspaceFocus(
                            workspaceID = resolvedWorkspaceID,
                            initialSurfaceID = resolvedSurfaceID
                        )
                    )
                }
            }
        }
    }

    BackHandler(enabled = backStack.isNotEmpty()) {
        backStack.removeAt(backStack.lastIndex)
    }

    val connectionBucket = when (uiState.connection) {
        ConnectionState.Loading, ConnectionState.Forgetting -> ConnectionBucket.LOADING
        is ConnectionState.Unpaired, ConnectionState.Pairing -> ConnectionBucket.UNPAIRED
        is ConnectionState.Online, is ConnectionState.Offline -> ConnectionBucket.CONNECTED
    }

    AnimatedContent(
        targetState = connectionBucket,
        transitionSpec = {
            fadeIn(animationSpec = tween(200)) togetherWith fadeOut(animationSpec = tween(180))
        },
        label = "connection-state"
    ) { bucket ->
        when (bucket) {
            ConnectionBucket.LOADING -> {
                Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator()
                }
            }
            ConnectionBucket.UNPAIRED -> {
                PairMacScreen(store = store, connection = uiState.connection)
            }
            ConnectionBucket.CONNECTED -> {
                val mac = uiState.connection.mac ?: return@AnimatedContent
                val topRoute = backStack.lastOrNull()

                if (topRoute != null) {
                    when (topRoute) {
                        is CompanionRoute.WorkspaceFocus -> {
                            WorkspaceFocusScreen(
                                store = store,
                                uiState = uiState,
                                workspaceID = topRoute.workspaceID,
                                initialSurfaceID = topRoute.initialSurfaceID,
                                onBack = { backStack.removeAt(backStack.lastIndex) },
                                onOpenDiff = { surfaceID ->
                                    backStack.add(
                                        CompanionRoute.Diff(
                                            workspaceID = topRoute.workspaceID,
                                            surfaceID = surfaceID
                                        )
                                    )
                                },
                                onOpenLiveTerminal = { surfaceID ->
                                    backStack.add(
                                        CompanionRoute.LiveTerminal(
                                            workspaceID = topRoute.workspaceID,
                                            surfaceID = surfaceID
                                        )
                                    )
                                }
                            )
                        }
                        is CompanionRoute.LiveTerminal -> {
                            LiveTerminalScreen(
                                store = store,
                                workspaceID = topRoute.workspaceID,
                                surfaceID = topRoute.surfaceID,
                                onBack = { backStack.removeAt(backStack.lastIndex) }
                            )
                        }
                        is CompanionRoute.Diff -> {
                            DiffScreen(
                                store = store,
                                actionsEnabled = uiState.globalSnapshot?.supportsDiffActions == true,
                                workspaceID = topRoute.workspaceID,
                                surfaceID = topRoute.surfaceID,
                                onBack = { backStack.removeAt(backStack.lastIndex) }
                            )
                        }
                        CompanionRoute.Settings -> {
                            SettingsScreen(
                                store = store,
                                uiState = uiState,
                                mac = mac,
                                onBack = { backStack.removeAt(backStack.lastIndex) },
                                onMacForgotten = {
                                    backStack.clear()
                                    viewModel.forgetMac()
                                }
                            )
                        }
                    }
                } else {
                    Scaffold(
                        bottomBar = {
                            NavigationBar {
                                NavigationBarItem(
                                    selected = selectedTab == CompanionTab.WORKSPACES,
                                    onClick = { selectedTab = CompanionTab.WORKSPACES },
                                    icon = { Icon(Icons.Default.Layers, contentDescription = "Workspaces") },
                                    label = { Text("Workspaces") }
                                )
                                NavigationBarItem(
                                    selected = selectedTab == CompanionTab.ULTRON,
                                    onClick = { selectedTab = CompanionTab.ULTRON },
                                    icon = { Icon(Icons.Default.AutoAwesome, contentDescription = "Ultron") },
                                    label = { Text("Ultron") }
                                )
                            }
                        }
                    ) { innerPadding ->
                        Box(modifier = Modifier.padding(bottom = innerPadding.calculateBottomPadding())) {
                            AnimatedContent(
                                targetState = selectedTab,
                                transitionSpec = {
                                    fadeIn(animationSpec = tween(200)) togetherWith fadeOut(animationSpec = tween(180))
                                },
                                label = "companion-tab"
                            ) { tab ->
                                when (tab) {
                                    CompanionTab.WORKSPACES -> {
                                        WorkspacesScreen(
                                            store = store,
                                            uiState = uiState,
                                            mac = mac,
                                            onOpenWorkspace = { workspaceID, surfaceID ->
                                                backStack.add(
                                                    CompanionRoute.WorkspaceFocus(
                                                        workspaceID = workspaceID,
                                                        initialSurfaceID = surfaceID
                                                    )
                                                )
                                            },
                                            onNewTask = { showTaskLauncher = true },
                                            onOpenSettings = { backStack.add(CompanionRoute.Settings) },
                                            onForgetMac = { showForgetDialog = true }
                                        )
                                    }
                                    // Discard dialogs, drafts, loaded diffs and their coroutines when Global access ends.
                                    CompanionTab.ULTRON -> key(uiState.globalSnapshot != null) {
                                        UltronScreen(
                                            store = store,
                                            uiState = uiState,
                                            mac = mac,
                                            onOpenWorkspace = { workspaceID, surfaceID ->
                                                backStack.add(
                                                    CompanionRoute.WorkspaceFocus(
                                                        workspaceID = workspaceID,
                                                        initialSurfaceID = surfaceID
                                                    )
                                                )
                                            },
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

    if (showTaskLauncher && uiState.canLaunchTask) {
        DirectTaskLauncherSheet(
            store = store,
            uiState = uiState,
            onDismiss = { showTaskLauncher = false }
        )
    }

    pendingPairConfirmation?.let { pendingCode ->
        AlertDialog(
            onDismissRequest = { pendingPairConfirmation = null },
            title = { Text("Pair with Mac?") },
            text = { Text("Only connect if you initiated this pairing link from your own Mac.") },
            confirmButton = {
                TextButton(
                    onClick = {
                        pendingPairConfirmation = null
                        val deviceName = Build.MODEL.ifBlank { "Android" }
                        viewModel.pairFromDeepLink(pendingCode, deviceName)
                    }
                ) {
                    Text("Connect")
                }
            },
            dismissButton = {
                TextButton(onClick = { pendingPairConfirmation = null }) {
                    Text("Cancel")
                }
            }
        )
    }

    if (showForgetDialog) {
        AlertDialog(
            onDismissRequest = { showForgetDialog = false },
            title = { Text("Forget this Mac?") },
            text = { Text("Tasks stay on the Mac. You can pair with it again any time.") },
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
                ) {
                    Text("Forget Mac")
                }
            },
            dismissButton = {
                TextButton(onClick = { showForgetDialog = false }) {
                    Text("Cancel")
                }
            }
        )
    }
}
