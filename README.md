<p align="center"><img src="assets/icon-1024.png" width="96" alt="Filewise"></p>

<h1 align="center">Filewise</h1>

<p align="center"><b>Rename files by what is inside them. A free, open-source Hazel alternative for Mac that needs no rules and runs entirely on your machine.</b></p>

<p align="center">
  <a href="https://filewise.gatheon.com/en/?ct=github-filewise-badge"><img src="https://img.shields.io/badge/Website-filewise.gatheon.com-1C6FD1?style=for-the-badge&logo=safari&logoColor=white" height="40" alt="Website: filewise.gatheon.com"></a>
  &nbsp;
  <a href="https://github.com/depthsky2016/filewise/releases/latest"><img src="https://img.shields.io/badge/Download-Free%20%C2%B7%20Mac-1F1A13?style=for-the-badge&logo=apple&logoColor=white" height="40" alt="Download"></a>
</p>

<p align="center">English · <a href="README.zh-CN.md">中文</a> · <a href="https://filewise.gatheon.com/en/?ct=github-filewise">Website</a> · <a href="https://github.com/depthsky2016/filewise/releases/latest">Download</a></p>

<p align="center">
  <a href="https://github.com/depthsky2016/filewise/stargazers"><img src="https://img.shields.io/github/stars/depthsky2016/filewise?style=flat-square" alt="Stars"></a>
  <a href="https://github.com/depthsky2016/filewise/releases/latest"><img src="https://img.shields.io/github/v/release/depthsky2016/filewise?style=flat-square&label=version" alt="Version"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue?style=flat-square" alt="MIT"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B%20·%20Apple%20silicon-black?style=flat-square&logo=apple" alt="macOS 14+">
</p>

![Filewise before and after table](https://filewise.gatheon.com/assets/shots/filewise-case-2-organized-en.webp)

```sh
brew install --cask gatheon-apps/tap/filewise
```

## Filewise and Hazel

Hazel is the classic Mac folder-automation app: you write rules ("if the name contains *invoice*, move it to Finance"), and it runs them. Filewise starts from the other end. It reads the file, then proposes a name, so a scan called `Scan0007.pdf` gets a name like `2026-07-01_Lease agreement.pdf` without any rule written for it.

| | Hazel | Filewise |
|---|---|---|
| Price | $42 | Free, MIT licensed |
| How it decides | Rules you write and maintain | Reads the content (PDF, Office, text, scans and screenshots) and proposes a name |
| Before anything changes | Rules run automatically | A table of proposals; only the rows you tick are renamed |
| Where the work happens | On your Mac | On your Mac, with a local model; no account, no upload |

If you already have good Hazel rules, keep them. Filewise is for the folders where no rule fits: Downloads, Desktop, scans from your phone.

## What it does

- Names files from their content. PDFs, Office documents and text files are read directly; scans and screenshots go through the Vision framework that ships with macOS (Chinese and English text recognition). Names follow a "when, who, what type, about what" pattern.
- Shows a table first. Each row lists what it read, the proposed name and how sure it is. Nothing is renamed until you tick the row.
- Can undo. Every rename is written to an undo log, and one click restores the original names.
- Keeps the original name when it cannot read a file. Garbled or weak content does not get an invented name.
- Never deletes files. It only renames and moves.
- Watches places where files land, such as Downloads and the Desktop, and prepares proposals in the background so you can confirm them later.
- Works as an everyday file manager too: tabs, dual panes, search, preview. Once you turn on the content index in Settings, you can also search by words inside files.

Website: https://filewise.gatheon.com/en/

## One real run

The numbers below come from a write-up on the website. It used 13 made-up demo files with names like IMG_4821 and 下载 (3), about 2.6 MB in total, on a Mac with an M3 chip and 16 GB of memory.

- The first run took 21.4 seconds, including the time to load the local model into memory. With the model already loaded, running the same files again took 1.0 second.
- 9 files received rename proposals: 6 correct, 1 roughly right, 2 wrong. The other 4 kept their original names.
- All 3 proposals marked as high confidence were correct. The mistakes were all in medium confidence.
- Applying the 9 renames took 0.1 seconds. After Undo, all 13 files had their original names back, and their contents were checked file by file and had not changed.

This ran the code from during the 0.8.1 development cycle, with the Qwen2.5-3B model of that time. 0.9.0 changed the default model and these numbers have not been re-measured. Thirteen files is a small sample and not an accuracy figure. Write-up (Chinese version of the page has the full table): https://filewise.gatheon.com/guides/real-test-organize-13-files-mac

## Install

- Website: https://filewise.gatheon.com/en/
- Homebrew: `brew install --cask gatheon-apps/tap/filewise`
- GitHub Releases: the Releases page of this repository

Requires Apple silicon and macOS 14 or later. The official installer is notarized by Apple and is about 3 MB. It does not contain a model. On first launch the app downloads a model file of about 2.7 GB from ModelScope or Hugging Face. If your Mac has Apple Intelligence turned on, the system model can be used and no download is needed. You can also point it at an Ollama you installed yourself.

## Privacy

- File contents, file names and paths are not uploaded. Reading, text recognition and naming all happen on your Mac. There is no account.
- The official installer sends anonymous usage statistics by default: feature events, app and system version, a random device ID and coarse buckets. No file names, paths or contents. You can turn it off in Settings.
- A build from source sends no statistics by default; the address has to be set explicitly at build time. In that case the Settings page says "this build has no analytics address configured".
- Update checks and model downloads are ordinary network requests. A build from source has no auto-update by default.

Privacy policy of the official build: https://filewise.gatheon.com/en/privacy

## Build from source and run the tests

Requirements: a Mac with Apple silicon, macOS 14 or later, Xcode with command line tools. `Package.swift` declares Swift tools version 5.9 as the minimum; the build and tests in this repository were verified with Xcode 27.2 (Swift 6.4.2). You also need python3 for the localization check script. The first build fetches Sparkle from GitHub.

Run the tests:

```bash
cd GuiweiApp
python3 Localization/loc.py build   # generate the language tables first; some tests read them
swift test
```

Some tests render views off-screen and some need a real model. The ones that need a model skip themselves unless the environment variables are set (`FILEWISE_REAL_MODEL=<path to gguf>`, `FW_PERF_REAL=1`). To run only the logic tests without rendering views:

```bash
swift test --skip Offscreen --skip Hosting --skip PermissionGuide
```

Build the app:

```bash
./build.sh
```

The output is `dist/Filewise.app`. The script runs the localization check, compiles, assembles the bundle and signs it ad hoc. Set `CODESIGN_IDENTITY` to use your own signing identity. It does not install into /Applications, does not notarize and uploads nothing.

A build from source differs from the official one in a few ways:

- No auto-update. The Sparkle feed is written and the updater started only when both `FILEWISE_FEED_URL` and `FILEWISE_SU_PUBLIC_KEY` are set.
- The default Bundle ID is `dev.local.filewise`, different from the official one, so macOS treats them as two separate apps. On the first run of your own build, permissions such as Full Disk Access have to be granted again. With ad-hoc signing you have to grant them again after every rebuild. Use `FILEWISE_BUNDLE_ID` to choose another value.
- No anonymous statistics. To use your own receiver, set `FILEWISE_TELEMETRY_ENDPOINT` and `FILEWISE_OPTIN_ENDPOINT`.
- The model is not bundled and is downloaded on first launch, like the official slim build.

On first launch the app guides you through granting Full Disk Access, which it needs to read file contents in Downloads, Desktop and Documents.

Data lives in `~/Library/Application Support/Filewise`. Deleting the app and that folder clears everything.

## Layout

```
GuiweiApp/                 Swift package
  Sources/Guiwei/          the app: UI, organizing engine, naming, undo, model download, updates
  Sources/FilewiseCore/    shared code such as string lookup
  Sources/CLlamaBridge/    a thin C bridge to llama.cpp
  Sources/FWCLI/           the fw command line tool
  Sources/FilewiseMCP/     a read-only MCP interface (experimental)
  Tests/                   unit tests
  Localization/            Chinese and English strings and the loc.py check
vendor/                    prebuilt llama.xcframework (macOS slice, about 10 MB)
assets/                    app icons
licenses/                  original license texts of llama.cpp and Sparkle
build.sh                   builds dist/Filewise.app from source
install.sh                 reads the official update feed and installs the latest official build
```

The app target in `Package.swift` is called `Guiwei`. That was an early internal name; the product has always been Filewise.

## Model and licenses

The default model is Qwen3.5-4B (Q4_K_M, about 2.7 GB), licensed under Apache-2.0, from the Qwen team at Alibaba Cloud. The GGUF conversion comes from unsloth/Qwen3.5-4B-GGUF. The repository contains no model weights; the download URLs and sha256 are in `GuiweiApp/Sources/Guiwei/ModelDownloader.swift`. Filewise also supports Apple Intelligence and Ollama. See [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) for the licenses of each model.

## License

The source code is released under the MIT License, see [LICENSE](LICENSE). The name and icons of Filewise are not covered by the MIT License, see [TRADEMARK.md](TRADEMARK.md). Licenses of third-party components and models are in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

## About the developer

I have a day job and build products with AI in the two hours I get each evening. I write down how it all works at [Side Giants](https://sidegiants.com/en/?ct=github-filewise) and post shorter notes [on X](https://x.com/sidegiants). More tools and recent posts are on [my GitHub profile](https://github.com/depthsky2016).

- [Shotbox](https://github.com/depthsky2016/shotbox): reads the text in every screenshot on-device, so you can find it later by any word.
- [Zapthen](https://github.com/depthsky2016/zapthen): hold the right mouse button to open a panel that searches apps, does quick math and browses the clipboard.
- [Freshen](https://github.com/depthsky2016/freshen): checks every app on your Mac for updates at once, installs them in one click and keeps the old version for 3 days.

## Feedback

Open an issue in this repository, or write to filewise@gatheon.com.
