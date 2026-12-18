/** @jsxImportSource @opentui/solid */
import { Plugin } from "@opencode/plugin/tui"
import { createSignal } from "solid-js"
import { loadConfig, type GigaamSttConfig } from "./config"
import { createRecorder, type RecorderHandle } from "./recorder"
import { transcribe } from "./transcribe"

type State = "idle" | "recording" | "processing"

const RECORDING_MODE = "gigaam-stt"
const DEFAULT_KEYBIND = "ctrl+r"

// Footer indicator: theme-adaptive colors — success green when idle,
// error red while recording (a red square running across hollow cells,
// the same square style as OpenCode's footer "model is working" indicator).
const REC_CELL_FILLED = "■"
const REC_CELL_EMPTY = "⬝"
const REC_CELLS = 8
const PULSE_INTERVAL_MS = 100

const squareSeq = (phase: number): string => {
  let s = ""
  for (let i = 0; i < REC_CELLS; i++) s += i === phase ? REC_CELL_FILLED : REC_CELL_EMPTY
  return s
}

const errorMessage = (error: unknown): string => {
  if (error instanceof Error) return error.message
  return String(error)
}

export default Plugin.define({
  id: "gigaam-stt",
  setup(context) {
    const [state, setState] = createSignal<State>("idle")
    const [config, setConfig] = createSignal<GigaamSttConfig | null>(null)
    const [recPhase, setRecPhase] = createSignal(0)

    let recorder: RecorderHandle | null = null
    let abortController: AbortController | null = null
    let popMode: (() => void) | null = null
    let maxTimer: ReturnType<typeof setTimeout> | null = null
    let submitTimer: ReturnType<typeof setTimeout> | null = null
    let pulseTimer: ReturnType<typeof setInterval> | null = null
    let disposed = false

    const notify = (message: string, variant: "info" | "success" | "warning" | "error" = "info") => {
      context.ui.toast.show({ message, variant, duration: variant === "error" ? 10000 : 3000 })
    }

    const refreshConfig = async (): Promise<GigaamSttConfig> => {
      const loaded = await loadConfig(context.options)
      if (!disposed) setConfig(loaded)
      return loaded
    }

    // Initial load feeds the keybind used by the keymap layers; every dictation
    // reloads the config, so edits to the config file apply without a restart.
    void refreshConfig().catch((error: unknown) => {
      notify(`gigaam-stt config error: ${errorMessage(error)}`, "error")
    })

    const clearMaxTimer = () => {
      if (maxTimer !== null) {
        clearTimeout(maxTimer)
        maxTimer = null
      }
    }

    const startPulse = () => {
      if (pulseTimer !== null) return
      setRecPhase(0)
      pulseTimer = setInterval(() => setRecPhase((p) => (p + 1) % REC_CELLS), PULSE_INTERVAL_MS)
    }

    const stopPulse = () => {
      if (pulseTimer === null) return
      clearInterval(pulseTimer)
      pulseTimer = null
    }

    const enterMode = () => {
      if (popMode === null) popMode = context.keymap.mode.push(RECORDING_MODE)
    }

    const exitMode = () => {
      const pop = popMode
      popMode = null
      pop?.()
    }

    const finish = () => {
      clearMaxTimer()
      stopPulse()
      if (state() !== "idle") setState("idle")
      exitMode()
    }

    const fail = (error: unknown) => {
      notify(`Voice input error: ${errorMessage(error)}`, "error")
      finish()
    }

    const insertText = (text: string, appendTrailingSpace: boolean) => {
      const editor = context.renderer.currentFocusedEditor
      if (editor === null || editor === undefined) {
        throw new Error("the prompt input is not focused; focus the prompt and try again")
      }
      const existing = editor.plainText ?? ""
      const separator = appendTrailingSpace && existing.length > 0 && !/\s$/.test(existing) ? " " : ""
      editor.insertText(separator + text)
    }

    // Best effort: after leaving the recording mode the keymap state settles,
    // then the built-in prompt.submit command sends the inserted transcript.
    const submitPrompt = () => {
      submitTimer = setTimeout(() => {
        submitTimer = null
        if (disposed) return
        try {
          context.keymap.dispatch("prompt.submit")
        } catch {
          // The transcript stays in the prompt; the user can submit manually.
        }
      }, 150)
    }

    async function start() {
      if (state() !== "idle" || recorder !== null) return
      let loaded: GigaamSttConfig
      try {
        loaded = await refreshConfig()
      } catch (error) {
        notify(`Cannot load gigaam-stt config: ${errorMessage(error)}`, "error")
        return
      }
      const handle = createRecorder(loaded.capture)
      try {
        await handle.start()
      } catch (error) {
        await handle.dispose().catch(() => undefined)
        fail(error)
        return
      }
      if (disposed) {
        await handle.cancel().catch(() => undefined)
        return
      }
      recorder = handle
      setState("recording")
      enterMode()
      startPulse()
      notify(`recording… ${loaded.keybind} — stop and insert, Esc — cancel`, "info")
      const maxSeconds = loaded.capture.maxSeconds
      if (maxSeconds > 0) {
        maxTimer = setTimeout(() => {
          maxTimer = null
          if (state() === "recording") void stop(false)
        }, maxSeconds * 1000)
      }
    }

    async function stop(send: boolean) {
      if (state() !== "recording" || recorder === null) return
      clearMaxTimer()
      setState("processing")
      const handle = recorder
      recorder = null
      let audioPath: string
      try {
        audioPath = await handle.stop()
      } catch (error) {
        await handle.dispose().catch(() => undefined)
        fail(error)
        return
      }
      const controller = new AbortController()
      abortController = controller
      try {
        const loaded = config() ?? (await loadConfig(context.options))
        const text = await transcribe(loaded.provider, audioPath, controller.signal)
        if (disposed || controller.signal.aborted) return
        if (text.length === 0) {
          notify("No speech detected — nothing inserted", "info")
        } else {
          insertText(text, loaded.output.appendTrailingSpace)
          notify("Transcript inserted into the prompt", "success")
          if (send) submitPrompt()
        }
      } catch (error) {
        if (!disposed && !controller.signal.aborted) fail(error)
      } finally {
        abortController = null
        await handle.dispose().catch(() => undefined)
        finish()
      }
    }

    function cancel() {
      if (state() === "recording" && recorder !== null) {
        const handle = recorder
        recorder = null
        void handle.cancel().catch(() => undefined)
        notify("Recording cancelled", "info")
        finish()
        return
      }
      if (state() === "processing" && abortController !== null) {
        abortController.abort()
        notify("Transcription cancelled", "info")
        // finish() runs in stop()'s finally block once the abort propagates.
      }
    }

    const keybindOf = (): string => config()?.keybind ?? DEFAULT_KEYBIND

    // Base-mode layer: starts recording when idle.
    context.keymap.layer(() => ({
      commands: [
        {
          id: "gigaam-stt.toggle",
          title: "Voice input",
          description: "Record the microphone, transcribe with GigaAM, and insert the text into the prompt",
          group: "Speech",
          palette: true,
          bind: keybindOf(),
          enabled: () => state() === "idle",
          run: () => {
            void start()
          },
        },
      ],
    }))

    // Recording-mode layer: owns input while recording or transcribing, so Esc
    // cancels instead of interrupting the session.
    context.keymap.layer(() => ({
      mode: RECORDING_MODE,
      commands: [
        {
          id: "gigaam-stt.stop",
          title: "Stop recording and insert transcript",
          bind: keybindOf(),
          enabled: () => state() === "recording",
          run: () => {
            void stop(false)
          },
        },
        {
          id: "gigaam-stt.stop_send",
          title: "Stop recording, insert transcript and send",
          bind: "return",
          enabled: () => state() === "recording",
          run: () => {
            void stop(true)
          },
        },
        {
          id: "gigaam-stt.cancel",
          title: "Cancel voice input",
          bind: "escape",
          enabled: () => state() !== "idle",
          run: () => cancel(),
        },
      ],
    }))

    // Prompt footer: TUI-style status indicator, prepended so it sits left of
    // the location path; in flow, so the path and shortcut hints stay visible
    // (the path truncates to make room). Idle: green square + "record";
    // recording: a red square running across hollow cells (the same square
    // style as OpenCode's footer "model is working" indicator) + "recording";
    // transcribing: nothing (Esc still cancels). Click: idle starts recording,
    // recording stops and inserts. Hotkeys (Ctrl+R / Enter / Esc) stay
    // available as well.
    type ClickEvent = { button: number }
    const onIndicatorClick = (event: ClickEvent) => {
      if (event.button !== 0) return // MouseButton.LEFT
      const current = state()
      if (current === "idle") void start()
      else if (current === "recording") void stop(false)
    }

    context.ui.slot({
      prepend: "prompt.footer.status",
      render: () => {
        const current = state()
        if (current === "processing") return null
        const idle = current === "idle"
        return (
          <box paddingLeft={2} flexShrink={0} flexDirection="row" onMouseUp={onIndicatorClick}>
            <text
              fg={
                idle
                  ? context.theme.text.feedback.success.base
                  : context.theme.text.feedback.error.base
              }
            >
              {idle ? REC_CELL_FILLED : squareSeq(recPhase())}
            </text>
            <text
              fg={idle ? context.theme.text.muted : context.theme.text.base}
              paddingLeft={1}
            >
              {idle ? "record" : "recording"}
            </text>
          </box>
        )
      },
    })

    return async () => {
      disposed = true
      clearMaxTimer()
      stopPulse()
      if (submitTimer !== null) {
        clearTimeout(submitTimer)
        submitTimer = null
      }
      if (recorder !== null) {
        const handle = recorder
        recorder = null
        await handle.cancel().catch(() => undefined)
      }
      if (abortController !== null) abortController.abort()
      exitMode()
    }
  },
})