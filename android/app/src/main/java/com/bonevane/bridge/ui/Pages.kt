package com.bonevane.bridge.ui

import androidx.activity.BackEventCompat
import androidx.activity.compose.PredictiveBackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.ContentTransform
import androidx.compose.animation.EnterTransition
import androidx.compose.animation.ExitTransition
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.SeekableTransitionState
import androidx.compose.animation.core.rememberTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/**
 * Shows one page at a time. Going back follows your finger the way Android's
 * own apps do it (predictive back): the page shrinks towards the edge you're
 * pushing it to, with the one you'd return to already behind it. Let go and it
 * leaves; pull back and it settles where it was.
 *
 * [parent] is the page back leads to, or null when back should leave the app
 * (Android animates that one by itself). [deeper] says whether going from the
 * first page to the second is a step in, which is what decides the direction
 * of an ordinary switch.
 */
@Composable
fun <T : Any> Pages(page: T, parent: T?, onBack: (T) -> Unit, deeper: (T, T) -> Boolean, content: @Composable (T) -> Unit) {
    val state = remember { SeekableTransitionState(page) }
    val scope = rememberCoroutineScope()
    /** The page being pulled away by a back gesture, if there is one. */
    var pulled by remember { mutableStateOf<T?>(null) }
    var fromRight by remember { mutableStateOf(false) }
    val pull = remember { Animatable(0f) }        // how far the finger has come, 0..1
    val leave = remember { Animatable(0f) }       // then, once let go, how far it has left

    LaunchedEffect(page) { if (state.currentState != page || state.targetState != page) state.animateTo(page) }

    PredictiveBackHandler(enabled = parent != null) { events ->
        val target = parent ?: return@PredictiveBackHandler
        val from = page
        try {
            events.collect { event ->
                if (pulled == null) {
                    leave.snapTo(0f)
                    fromRight = event.swipeEdge == BackEventCompat.EDGE_RIGHT
                    pulled = from
                    state.seekTo(0f, target)           // puts the page to return to behind this one
                }
                pull.snapTo(event.progress)
            }
            if (pulled == null) {                      // the back button: no gesture to follow
                onBack(target)
                return@PredictiveBackHandler
            }
            leave.animateTo(1f, tween(220))
            onBack(target)
            state.snapTo(target)
            pulled = null
            pull.snapTo(0f)
        } catch (e: CancellationException) {
            scope.launch {                             // this one is cancelled; settle in another
                pull.animateTo(0f, tween(180))
                state.snapTo(from)
                pulled = null
            }
            throw e
        }
    }

    rememberTransition(state, label = "page").AnimatedContent(
        transitionSpec = {
            if (pulled != null) {
                // Drawn by hand below; the page to return to goes underneath.
                ContentTransform(EnterTransition.None, ExitTransition.KeepUntilTransitionsFinished, targetContentZIndex = -1f, sizeTransform = null)
            } else {
                // Deeper pages come in from the right, and leave the way they came.
                val way = if (deeper(initialState, targetState)) 1 else -1
                (slideInHorizontally { it / 6 * way } + fadeIn()) togetherWith (slideOutHorizontally { -it / 6 * way } + fadeOut())
            }
        },
    ) { shown ->
        val moving = pulled
        Box(
            when (moving) {
                null -> Modifier
                shown -> Modifier.graphicsLayer {
                    val way = if (fromRight) -1f else 1f
                    val p = pull.value
                    scaleX = 1f - 0.1f * p
                    scaleY = scaleX
                    translationX = way * (p * (size.width * 0.05f - 8.dp.toPx()) + leave.value * size.width * 0.25f)
                    alpha = 1f - leave.value
                    shape = RoundedCornerShape((32 * (p * 4).coerceAtMost(1f)).dp)
                    clip = true
                }
                else -> Modifier
                    .graphicsLayer {
                        val way = if (fromRight) 1f else -1f
                        translationX = way * 32.dp.toPx() * (1f - leave.value)
                    }
                    .drawWithContent {
                        drawContent()
                        drawRect(Color.Black, alpha = 0.35f * (1f - leave.value))
                    }
            }
        ) { content(shown) }
    }
}
