import { spawn } from "node:child_process"
import { mkdtemp, rm, stat } from "node:fs/promises"
import { tmpdir } from "node:os"
import path from "node:path"
import type { CaptureConfig } from "./config"

export type RecorderHandle = {
  start(): Promise<void>
  /** Stops recording gracefully (SIGTERM so ffmpeg finalizes the WAV) and returns the audio path. */
  stop(): Promise<string>
  /** Kills the recorder and removes the temporary directory without producing audio. */
  cancel(): Promise<void>
  /** Removes the temporary directory. Call after stop() has consumed the audio. */
  dispose(): Promise<void>
}

const delay = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms))

export function createRecorder(config: CaptureConfig): RecorderHandle {
  let child: ReturnType<typeof spawn> | null = null
  let tempDir: string | null = null
  let outputPath = ""
  let stderr = ""
  let spawnError: Error | null = null
  let exited = false
  let exitResolve: (() => void) | null = null

  const whenExited = (): Promise<void> =>
    new Promise((resolve) => {
      if (exited) {
        resolve()
        return
      }
      exitResolve = resolve
    })

  const stderrTail = (): string => {
    const text = stderr.trim()
    return text.length === 0 ? "" : `ffmpeg: ${text.slice(-300)}`
  }

  const removeTemp = async (): Promise<void> => {
    if (tempDir === null) return
    const directory = tempDir
    tempDir = null
    await rm(directory, { force: true, recursive: true }).catch(() => undefined)
  }

  return {
    async start() {
      tempDir = await mkdtemp(path.join(tmpdir(), "opencode-stt-"))
      outputPath = path.join(tempDir, "recording.wav")
      child = spawn(
        config.ffmpegPath,
        [
          "-hide_banner",
          "-nostdin",
          "-loglevel",
          "warning",
          "-f",
          config.inputFormat,
          "-i",
          config.input,
          "-vn",
          "-acodec",
          "pcm_s16le",
          "-ar",
          String(config.sampleRate),
          "-ac",
          String(config.channels),
          "-y",
          outputPath,
        ],
        { stdio: ["ignore", "ignore", "pipe"] },
      )
      const process = child
      process.stderr?.on("data", (chunk: Buffer) => {
        stderr += chunk.toString()
        if (stderr.length > 4000) stderr = stderr.slice(-4000)
      })
      process.on("error", (error: Error) => {
        spawnError = error
        exited = true
        exitResolve?.()
      })
      process.on("exit", () => {
        exited = true
        exitResolve?.()
      })
      // Give ffmpeg a moment to fail fast on a missing binary or broken device.
      await delay(150)
      if (spawnError !== null) throw spawnError
      if (exited) throw new Error(`ffmpeg exited immediately. ${stderrTail()}`)
    },

    async stop() {
      if (child === null) throw new Error("Recorder is not running")
      child.kill("SIGTERM")
      await Promise.race([whenExited(), delay(3000)])
      if (!exited) {
        child.kill("SIGKILL")
        await whenExited()
      }
      const info = await stat(outputPath).catch(() => null)
      if (info === null) {
        throw new Error(`ffmpeg did not create an audio file. ${stderrTail()}`)
      }
      if (info.size < config.minBytes) {
        throw new Error(
          `Recording is too small (${info.size} bytes); check the microphone device and permissions. ${stderrTail()}`,
        )
      }
      return outputPath
    },

    async cancel() {
      if (child !== null && !exited) {
        child.kill("SIGKILL")
        await whenExited()
      }
      child = null
      await removeTemp()
    },

    async dispose() {
      child = null
      await removeTemp()
    },
  }
}