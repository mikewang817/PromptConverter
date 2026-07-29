# PromptConverter

PromptConverter is a native macOS menu-bar utility that rewrites or translates text into clear English without forcing you to leave the app where you are typing.

## Highlights

- **Works across apps:** converts selected text first, otherwise the focused text field or composer.
- **Universal fallback:** convert clipboard text from the menu even when an app, VM, remote desktop, canvas editor, or terminal does not expose editable text to macOS.
- **Two triggers:** `Control-Option-Space` anywhere, or three quick spaces while typing.
- **Multiple AI backends:** local Ollama or any OpenAI-compatible API.
- **Safe replacement:** verifies focus before keyboard-based replacement and restores the previous clipboard after pasting.
- **Selection aware:** a selected fragment can be converted without replacing the rest of the document.
- **Private credentials:** API keys are stored in macOS Keychain, not UserDefaults.

## Requirements

- macOS 13 or newer
- Swift 6 to build from source
- One of:
  - Ollama running locally, or
  - an OpenAI-compatible chat-completions endpoint

For the default Ollama setup:

```bash
ollama pull gemma4:e2b-mlx
ollama serve
```

## Build and run

```bash
./scripts/build_app.sh
open build/PromptConverter.app
```

The build script creates and ad-hoc signs a menu-bar app. For distribution, provide a signing identity:

```bash
SIGN_IDENTITY="Developer ID Application: Your Name" ./scripts/build_app.sh
```

You can also run a development build with `swift run PromptConverter`.

## Tests

Run the offline unit tests:

```bash
swift test
```

To run the prompt-quality regression corpus against a local Ollama model:

```bash
OLLAMA_MODEL=gemma4:e2b-mlx swift test --filter AIClientTests/testLocalOllamaRegressionCorpusWhenEnabled
```

## First-time setup

1. Open **Settings** from the wand icon in the menu bar.
2. Choose **Ollama** or **OpenAI Compatible**.
3. Enter the endpoint, model, and API key if required.
4. Click **Test & Load Models**.
5. Grant Accessibility and Input Monitoring in System Settings.
6. Save settings. If macOS has just granted Input Monitoring, relaunching the app may still be required.

Accessibility lets PromptConverter read and replace focused text. Input Monitoring lets it detect global triggers. Clipboard conversion remains available when focused-text access is unavailable.

## Usage

### Focused text

Select text—or place the cursor in a composer—and press:

```
Control-Option-Space
```

PromptConverter converts the selection when there is one; otherwise it converts the focused composer. Three quick spaces can also trigger conversion when that option is enabled.

### Clipboard fallback

Copy text, click the menu-bar wand, and choose **Convert Clipboard**. The converted result is left on the clipboard, ready to paste anywhere. This is the reliable path for virtual machines, remote desktops, unusual web canvases, and apps that hide text from macOS Accessibility.

### Terminals

For known terminal apps, PromptConverter tracks text typed or pasted after launch, then replaces that command line without selecting terminal scrollback. Complex shell history edits, autocomplete rewrites, cursor movement, and multiline commands cannot always be reconstructed safely; use clipboard conversion for those cases.

## Prompt profiles

- **Vibe Coder Prompt:** faithful multilingual coding-prompt rewrite.
- **Natural American English:** general translation and copy editing.
- **Concise Coding Task:** concise coding-agent instructions without dropping meaning.
- **Custom:** any user-defined transformation prompt.

The optional fidelity review performs a second model pass. It is off by default for speed and compatibility. If enabled and that pass fails, PromptConverter still uses the successful first draft.

## Diagnostics

Open **Diagnostic Log** from the menu-bar menu, or run:

```bash
tail -n 100 ~/Library/Logs/PromptConverter.log
```
