package com.darkroom.programa.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Block
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.outlined.LinkOff
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ElevatedCard
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.store.CompanionUiState
import com.darkroom.programa.store.ConnectionState
import com.darkroom.programa.transport.PairedMac
import com.darkroom.programa.ui.theme.ProgramaColors
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsScreen(
    store: CompanionStore,
    uiState: CompanionUiState,
    mac: PairedMac,
    appVersion: String,
    onBack: () -> Unit,
    onForgetComputer: () -> Unit
) {
    val scope = rememberCoroutineScope()
    var reconnecting by remember { mutableStateOf(false) }
    val offline = uiState.connection as? ConnectionState.Offline
    val snapshot = uiState.workspaceSnapshot
    val (statusLabel, statusColor) = when {
        reconnecting -> "Reconnecting…" to ProgramaColors.StatusNeedsYou
        offline != null -> "Offline" to MaterialTheme.colorScheme.error
        uiState.streaming -> "Live Stream" to ProgramaColors.StatusWorking
        else -> "Online" to ProgramaColors.StatusWorking
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("Settings") },
                navigationIcon = {
                    IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "Back") }
                }
            )
        }
    ) { padding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 16.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp)
        ) {
            SettingsCard("Computer") {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(
                            text = snapshot?.hostName ?: mac.name,
                            style = MaterialTheme.typography.titleMedium,
                            fontWeight = FontWeight.SemiBold,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                        snapshot?.hostPlatform?.let {
                            Text(it.title, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        Text(
                            text = mac.ticket,
                            style = MaterialTheme.typography.bodySmall,
                            fontFamily = FontFamily.Monospace,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                    }
                    Spacer(Modifier.width(12.dp))
                    StatusDot(statusColor)
                    Spacer(Modifier.width(6.dp))
                    Text(statusLabel, style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.SemiBold, color = statusColor)
                }
                if (offline != null && !reconnecting) {
                    Text(offline.issue.label, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
                }
                HorizontalDivider()
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    FilledTonalButton(
                        onClick = {
                            reconnecting = true
                            scope.launch {
                                store.refreshAll()
                                reconnecting = false
                            }
                        },
                        enabled = !reconnecting,
                        modifier = Modifier.weight(1f)
                    ) {
                        if (reconnecting) {
                            CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
                        } else {
                            Icon(Icons.Default.Refresh, contentDescription = null)
                        }
                        Spacer(Modifier.width(8.dp))
                        Text(if (offline != null) "Retry" else "Refresh")
                    }
                    OutlinedButton(
                        onClick = onForgetComputer,
                        enabled = !reconnecting,
                        colors = ButtonDefaults.outlinedButtonColors(contentColor = MaterialTheme.colorScheme.error),
                        modifier = Modifier.weight(1f)
                    ) {
                        Icon(Icons.Outlined.LinkOff, contentDescription = null)
                        Spacer(Modifier.width(8.dp))
                        Text("Forget Computer…")
                    }
                }
            }

            SettingsCard("Mobile Access") {
                CapabilityRow("View Workspaces", uiState.canViewWorkspaces)
                CapabilityRow("Control Workspaces", uiState.canControlWorkspaces)
                CapabilityRow("Global Chat (Ultron)", uiState.canUseGlobalChat)
                Text(
                    "Change these on your computer in Programa Settings → Mobile Access.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }

            SettingsCard("About") {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("App Version", style = MaterialTheme.typography.bodyMedium, modifier = Modifier.weight(1f))
                    Text(appVersion, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
    }
}

@Composable
private fun SettingsCard(title: String, content: @Composable () -> Unit) {
    ElevatedCard(modifier = Modifier.fillMaxWidth()) {
        Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(title, style = MaterialTheme.typography.titleSmall, color = MaterialTheme.colorScheme.primary)
            content()
        }
    }
}

@Composable
private fun CapabilityRow(label: String, enabled: Boolean) {
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        Icon(
            if (enabled) Icons.Default.CheckCircle else Icons.Default.Block,
            contentDescription = null,
            tint = if (enabled) ProgramaColors.StatusWorking else MaterialTheme.colorScheme.onSurfaceVariant
        )
        Text(label, style = MaterialTheme.typography.bodyMedium, modifier = Modifier.weight(1f))
        Text(
            if (enabled) "On" else "Off",
            style = MaterialTheme.typography.labelMedium,
            color = if (enabled) ProgramaColors.StatusWorking else MaterialTheme.colorScheme.onSurfaceVariant
        )
    }
}
