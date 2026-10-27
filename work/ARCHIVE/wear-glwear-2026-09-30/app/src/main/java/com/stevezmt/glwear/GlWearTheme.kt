package com.stevezmt.glwear

import androidx.compose.runtime.Composable
import androidx.wear.compose.material3.MaterialTheme

/**
 * Wear Material 3 theme, in the shape the official ComposeStarter sample uses
 * (a single dynamic-colour-scheme MaterialTheme wrapper).  We keep it minimal on
 * purpose: the whole UI is a status line, a log and three buttons.
 */
@Composable
fun GlWearTheme(content: @Composable () -> Unit) {
    MaterialTheme(content = content)
}
