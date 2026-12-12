# Agent tab icons

The SVGs in this folder are the agent logos shown on terminal tabs when Programa detects a coding agent in that terminal.

- **Source:** https://github.com/lobehub/lobe-icons, `packages/static-svg/icons/`
- **Pinned commit:** `a94750e3f5f8fc33757b839d85030e742284e43a`
- **License:** MIT, Copyright (c) 2023 LobeHub (text below)

| Asset | Lobe Icons file |
|---|---|
| `AgentIconAntigravity` | `antigravity.svg` |
| `AgentIconClaudeCode` | `claudecode-color.svg` |
| `AgentIconCodex` | `codex-color.svg` |
| `AgentIconCopilot` | `githubcopilot.svg` |
| `AgentIconCursor` | `cursor.svg` |
| `AgentIconGeminiCLI` | `geminicli-color.svg` |
| `AgentIconOpenCode` | `opencode.svg` |
| `AgentIconAmp` | `amp-color.svg` |
| `AgentIconCline` | `cline.svg` |
| `AgentIconGoose` | `goose.svg` |
| `AgentIconGrok` | `grok.svg` |
| `AgentIconKiro` | `kiro-color.svg` |
| `AgentIconQwen` | `qwen-color.svg` |

Aider, Factory Droid, Letta Code and Pi have no mark in Lobe Icons (its `pi.svg` is Inflection's Pi, a different product). `AgentIconAider`, `AgentIconDroid`, `AgentIconLetta` and `AgentIconPi` are monograms drawn for Programa: a rounded square with the letter A, D, L or π cut out. They are original artwork, not those projects' logos. Antigravity uses the monochrome file because `antigravity-color.svg` relies on masks and blur filters that Xcode's SVG compiler does not render.

Local changes to each file: the `<title>` element and the inline `style` attribute are removed, and `width`/`height` of `1em` become `24`. The monochrome logos (Antigravity, Cline, Copilot, Cursor, Goose, Grok, OpenCode) replace `fill="currentColor"` with `#000000` for the light appearance and a second file with `#FFFFFF` for the dark appearance. Path data is re-serialized with spaces between values and explicit arc flags, because Xcode's SVG compiler rejects the compact flag form; the geometry is identical.

The logos are trademarks of their respective owners and are used here only to identify the tool running in a tab.

## Lobe Icons license

MIT License

Copyright (c) 2023 LobeHub

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
