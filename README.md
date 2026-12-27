<div align="center">

<img src="docs/images/icon.png" width="112" alt="BetterTeX icon">

# BetterTeX

**A native LaTeX workspace for macOS.**<br>
Write, compile and preview in one window — with Overleaf sync and your coding agents built in.<br>
Jump between source and PDF down to the word. The download is about **3 MB**.

[![Release](https://img.shields.io/badge/release-v0.1.0--beta.1.1-0A84FF?style=flat-square)](https://github.com/tangshunpu/BetterTeX/releases)
[![Platform](https://img.shields.io/badge/macOS-13%2B-1C1C1E?style=flat-square&logo=apple&logoColor=white)](#install)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-8E8E93?style=flat-square)](#install)
[![Swift](https://img.shields.io/badge/Swift-6-F05138?style=flat-square&logo=swift&logoColor=white)](https://swift.org)
[![Download size](https://img.shields.io/badge/download-3%20MB-FF9F0A?style=flat-square)](https://github.com/tangshunpu/BetterTeX/releases)
[![License](https://img.shields.io/badge/license-MIT-30D158?style=flat-square)](LICENSE)

[**Download**](https://github.com/tangshunpu/BetterTeX/releases) · [简体中文](README.zh-CN.md) · [User guide (中文)](docs/guide.zh-CN.md)

<img src="docs/images/workspace.png" alt="BetterTeX workspace: sidebar, LaTeX editor, PDF preview and agent panel">

</div>

## Features

<img src="docs/images/dev-summary-2026-11-12.png" alt="BetterTeX highlights: structure highlighting, word-level sync, AI agent, word-level diff, smart compile, one-click Overleaf and smart completion">

### Highlights

- 🎯 **Two-way jump, down to the word.** `⌘`-click the PDF to land on the exact character in your source; `⌘`-click the source to mark that word on the page. It keeps landing in the right place after edits you have not built yet.
- 🪶 **About 3 MB.** BetterTeX uses native Swift, AppKit and PDFKit and ships without a bundled browser.
- 🧭 **Structure you can see.** Sections, figures and tables are marked in the editor and gutter, with a matching outline under the file list.
- 🔍 **Word-level diff.** Hover the gutter change strip to see exactly which words changed; click for the full detail.
- ⚡ **Smart compile.** Live compile waits for a meaningful edit. A successful build updates the PDF beside your main `.tex` file. A failed build keeps the last good PDF.
- 🤖 **Agents that point at your paper.** Codex, Claude Code, and Antigravity replies typeset LaTeX and link to source lines and PDF pages you can jump to.

| | |
| --- | --- |
| ✍️ **Editor** | Syntax colouring, outline, command / citation / path completion, and full figure, table and list templates with matching `\end` |
| ⚡ **Live preview** | Auto-compile with latexmk, pdfLaTeX, XeLaTeX or LuaLaTeX; `⌘`-click to jump between source and PDF, accurate to the word |
| 🗂️ **Project home** | Local and Overleaf projects in one searchable list — click to open |
| 🍃 **Overleaf sync** | Real-time or interval sync, collaborator cursors, comments |
| 🤖 **Agents** | Run multiple Codex, Claude Code and Antigravity chats in tabs. Paste images, pick answers and adjust reasoning effort on supported models |
| 🔀 **Git** | Pull, commit and push without leaving the window |
| 🖼️ **Quick insert** | Drop or paste an image and get a ready-made `figure` |
| 🪶 **Native** | Swift + AppKit + PDFKit. About 3 MB to download |
| 🌐 **Languages** | English and Simplified Chinese; choose System Default or a language in **BetterTeX → Settings…** (`⌘,`), then reopen the app |
| ⬇️ **Updates** | GitHub Release notices preserve editor focus; choose to download, verify the publisher's Ed25519 signature, install and restart. Automatic checks and prerelease options are in Settings |

## Project home & sign-in

Keep multiple projects in one searchable list, filter by local or Overleaf, and sort by name, location or last modified time. The screenshot below uses six sample projects.

<img src="docs/images/projects.jpg" alt="BetterTeX project home with six sample projects, search, filters and an Overleaf sign-in button">

Sign in to Overleaf in a dedicated window. Once signed in, your Overleaf projects appear on the project home, ready to download and open.

<p align="center">
  <img src="docs/images/overleaf-login.jpg" width="520" alt="Overleaf sign-in window in BetterTeX">
</p>

## Install

1. Download the `.dmg` from [Releases](https://github.com/tangshunpu/BetterTeX/releases) and drag **BetterTeX** into Applications.
2. First launch: right-click the app and choose **Open** — this beta has not been notarized by Apple.

You also need a TeX distribution such as [MacTeX](https://www.tug.org/mactex/) or [TinyTeX](https://yihui.org/tinytex/). The optional agent panel uses your local [Codex CLI](https://github.com/openai/codex), [Claude Code](https://claude.com/claude-code), or [Antigravity CLI](https://antigravity.google/docs/cli/getting-started/).

- **Codex** offers GPT-6.3-Astra (`gpt-6.3-astra`) and reasoning levels from the local CLI cache, including `persistent` when available. An older CLI may reject a model listed in the menu. BetterTeX chooses the newer of the npm CLI and the CLI bundled with the ChatGPT desktop app, while respecting custom launchers. Check the selected path in **Workspace → Local Tools**.
- **Antigravity** requires the standalone [Antigravity CLI](https://antigravity.google/docs/cli/getting-started/). The old IDE shortcut named `agy` only launches the editor. Run `agy models` to check the installation and `agy` if prompted to sign in. BetterTeX checks `~/.local/bin/agy` automatically. For custom installations, choose **Workspace → Local Tools → Detect Again**.

**Agent networking.** BetterTeX passes your login shell’s proxy environment variables to the locally installed CLIs. Without configured proxy variables, connections remain direct. It does not change system or CLI proxy settings, and no proxy address is built in. After changing your shell configuration, use **Workspace → Local Tools → Detect Again** and retry the message.

## Build from source

```sh
git clone https://github.com/tangshunpu/BetterTeX.git && cd BetterTeX
./script/build_and_run.sh    # build and launch (Swift 6 / Xcode 16+)
./script/test.sh             # run the tests
```

## Good to know

- **Beta.** Please report any issues you encounter. English and Simplified Chinese interfaces are available.
- **Your accounts stay yours.** Agents run through your own CLIs, and Overleaf keeps only a session cookie — BetterTeX never sees a password or API key.
- **Overleaf has no public API.** Sync uses the endpoints of Overleaf's own editor and may need updates when Overleaf changes.

## Contributing

Issues and pull requests are welcome — please target the `dev` branch.

## License

[MIT](LICENSE) © Shunpu Tang. Third-party notices are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

<sub>BetterTeX is an independent project, not affiliated with Overleaf, OpenAI or Anthropic.</sub>
