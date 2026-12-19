package dev.mostik

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Path
import android.os.Bundle
import android.os.SystemClock
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo as Node
import kotlinx.coroutines.flow.MutableStateFlow
import kotlin.math.abs

/** Only explicit input from the current edge session. No window event subscription. */
class EdgeInput : AccessibilityService() {
    companion object { internal val current = MutableStateFlow<EdgeInput?>(null) }
    private var press: Triple<Int,Int,Long>? = null
    override fun onServiceConnected() {
        current.value = this
        LinkService.start(this)
    }
    override fun onAccessibilityEvent(event: AccessibilityEvent?) {}
    override fun onInterrupt() { cancel() }
    override fun onDestroy() {
        cancel()
        keyboard(false)
        if (current.value === this) current.value = null
        super.onDestroy()
    }
    fun cancel() { press = null }
    /** While the PC cursor is here, typing comes from the PC keyboard: keep the on-screen one hidden. */
    fun keyboard(hidden: Boolean) {
        runCatching { softKeyboardController.setShowMode(if (hidden) SHOW_MODE_HIDDEN else SHOW_MODE_AUTO) }
    }
    fun down(x:Int,y:Int) { press = Triple(x,y,SystemClock.uptimeMillis()) }
    fun up(x:Int,y:Int) {
        val (a,b,t) = press ?: return
        cancel()
        val held = SystemClock.uptimeMillis()-t
        val moved = abs(a-x)+abs(b-y) > 12
        if (moved && held > 550) {
            // Keep the finger down for the long press before continuing the drag.
            val first = GestureDescription.StrokeDescription(Path().apply { moveTo(a.toFloat(),b.toFloat()) },0,610,true)
            val next = first.continueStroke(Path().apply {
                moveTo(a.toFloat(),b.toFloat()); lineTo(x.toFloat(),y.toFloat())
            },610,290,false)
            dispatchGesture(GestureDescription.Builder().addStroke(first).addStroke(next).build(),null,null)
        } else swipe(a,b,if (moved) x else a,if (moved) y else b,if (moved) 210 else if (held > 550) 650 else 45)
    }
    fun swipe(x:Int,y:Int,u:Int,v:Int,duration:Long) {
        val path = Path().apply {
            moveTo(x.toFloat(),y.toFloat())
            if (x!=u || y!=v) lineTo(u.toFloat(),v.toFloat())
        }
        dispatchGesture(GestureDescription.Builder().addStroke(
            GestureDescription.StrokeDescription(path,0,duration)).build(),null,null)
    }
    fun key(code:Int, unicode:Int, ctrl:Boolean) {
        val n = findFocus(Node.FOCUS_INPUT) ?: return
        if (!n.isEditable || n.isPassword || !n.isEnabled || !n.isVisibleToUser) return
        val text = n.text?.toString().orEmpty()
        if (text.length > 65536) return
        val a = n.textSelectionStart.takeIf { it in 0..text.length } ?: text.length
        val b = n.textSelectionEnd.takeIf { it in 0..text.length } ?: a
        var start = minOf(a,b)
        var end = maxOf(a,b)
        fun select(i:Int,j:Int=i) = n.performAction(Node.ACTION_SET_SELECTION, Bundle().apply {
            putInt(Node.ACTION_ARGUMENT_SELECTION_START_INT,i)
            putInt(Node.ACTION_ARGUMENT_SELECTION_END_INT,j)
        })
        fun prev(i:Int) = if (i==0) 0 else text.offsetByCodePoints(i,-1)
        fun next(i:Int) = if (i==text.length) i else text.offsetByCodePoints(i,1)
        if (ctrl) {
            when(code) {
                30 -> select(0,text.length)
                46 -> n.performAction(Node.ACTION_COPY)
                47 -> n.performAction(Node.ACTION_PASTE)
                45 -> n.performAction(Node.ACTION_CUT)
            }
            return
        }
        val insert = when(code) {
            14 -> { if (start==end) start=prev(start); "" }
            111 -> { if (start==end) end=next(end); "" }
            105 -> { select(if (a==b) prev(a) else start); return }
            106 -> { select(if (a==b) next(b) else end); return }
            102 -> { select(0); return }
            107 -> { select(text.length); return }
            28,96 -> {
                if (android.os.Build.VERSION.SDK_INT>=30 && !n.isMultiLine &&
                    n.performAction(Node.AccessibilityAction.ACTION_IME_ENTER.id)) return
                "\n"
            }
            else -> if (unicode in 32..0x10ffff && unicode !in 0xd800..0xdfff)
                String(Character.toChars(unicode)) else return
        }
        if (n.performAction(Node.ACTION_SET_TEXT,Bundle().apply {
            putCharSequence(Node.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE,text.replaceRange(start,end,insert))
        })) select(start+insert.length)
    }
}
