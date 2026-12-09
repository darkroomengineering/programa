package com.darkroom.programa

import android.app.Application
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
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
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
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
import com.darkroom.programa.ui.DiffScreen
import com.darkroom.programa.ui.DirectTaskLauncherSheet
import com.darkroom.programa.ui.PairMacScreen
import com.darkroom.programa.ui.UltronScreen
import com.darkroom.programa.ui.WorkspaceFocusScreen
import com.darkroom.programa.ui.WorkspacesScreen
import com.darkroom.programa.ui.theme.ProgramaTheme
import kotlinx.coroutines.launch

class CompanionViewModel(application: Application) : AndroidViewModel(application) {
    private val keystore = EncryptedCompanionKeystore(application)
    private val client = IrohCompanionClient(keystore)
    val store = CompanionStore(client, keystore, viewModelScope)

    init {
        viewModelScope.launch {
            store.launch()
        }
    }

    override fun onCleared() {
        super.onCleared()
        viewModelScope.launch { store.suspendTransport() }
    }
}

private enum class CompanionTab {
    WORKSPACES,
    ULTRON
}

private sealed interface CompanionRoute {
    data class WorkspaceFocus(val workspaceID: String, val initialSurfaceID: String?) : CompanionRoute
    data class Diff(val workspaceID: String, val surfaceID: String) : CompanionRoute
}

class MainActivity : ComponentActivity() {
    private val viewModel: CompanionViewModel by viewModels()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent {
            ProgramaTheme {
                ProgramaCompanionRoot(store = viewModel.store)
            }
        }
    }
}

@Composable
private fun ProgramaCompanionRoot(store: CompanionStore) {
    val uiState by store.state.collectAsState()
    val scope = rememberCoroutineScope()
    val lifecycleOwner = LocalLifecycleOwner.current

    var selectedTab by remember { mutableStateOf(CompanionTab.WORKSPACES) }
    val backStack = remember { mutableStateListOf<CompanionRoute>() }
    var showTaskLauncher by remember { mutableStateOf(false) }
    var showForgetDialog by remember { mutableStateOf(false) }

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

    BackHandler(enabled = backStack.isNotEmpty()) {
        backStack.removeAt(backStack.lastIndex)
    }

    when (val connection = uiState.connection) {
        ConnectionState.Loading, ConnectionState.Forgetting -> {
            Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                CircularProgressIndicator()
            }
        }
        is ConnectionState.Unpaired, ConnectionState.Pairing -> {
            PairMacScreen(store = store, connection = connection)
        }
        is ConnectionState.Online, is ConnectionState.Offline -> {
            val mac = connection.mac!!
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
                            }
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
                        when (selectedTab) {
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
                                    onForgetMac = { showForgetDialog = true }
                                )
                            }
                            CompanionTab.ULTRON -> {
                                UltronScreen(
                                    store = store,
                                    uiState = uiState,
                                    mac = mac,
                                    onForgetMac = { showForgetDialog = true }
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    if (showTaskLauncher) {
        DirectTaskLauncherSheet(
            store = store,
            uiState = uiState,
            onDismiss = { showTaskLauncher = false }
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
