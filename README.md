# Polylens

Polylens is a Safari Web Extension app for macOS 26, iOS 26, and iPadOS 26. It translates visible page text in place after explicit user action, sending text directly to the selected AI provider: OpenAI, Google Gemini, OpenRouter, or Groq. On macOS it can also translate with your ChatGPT Plus or Pro plan, without an API key.

## Project Layout

- `WebExtension/`: Manifest V3 extension resources.
- `Sources/PolylensCore/`: Testable shared Swift logic for provider clients, saved models, settings, Keychain, usage logging, retry behavior, and request chunking.
- `Sources/PolylensAppUI/`: SwiftUI containing app UI for settings, API-key setup, model selection, behavior controls, and usage summaries.
- `Sources/PolylensExtensionCore/`: Native message dispatch logic used by the Safari extension handler.
- `Tests/`: Swift Testing suites for core, app UI, native extension logic, plus Node tests for selected WebExtension behavior.
- `Polylens/`: Xcode project plus app and extension target glue.

## Xcode Notes

Open `Polylens/Polylens.xcodeproj` in Xcode 26. The project contains macOS and iOS app targets plus matching Safari Web Extension targets. Shared Swift logic is exposed through the local Swift package at the repository root, so package logic can be tested independently with `swift test`.

Bundle identifiers:

- App: `com.kutomo.polylens`
- iOS extension: `com.kutomo.polylens.Extension`
- macOS extension: `com.kutomo.polylens.Extension`

App group and shared Keychain access group:

- App group: `group.com.kutomo.polylens`
- Keychain access group: `$(AppIdentifierPrefix)com.kutomo.polylens`

To run your own signed build, select your development team for all four targets, and replace the identifiers above with your own in the Xcode project, both `.entitlements` files, `Sources/PolylensCore/AppConstants.swift`, and `NATIVE_APP_ID` in `WebExtension/background.js`. API keys and the ChatGPT sign-in need a signed build, because an unsigned app can't use the shared Keychain. The commands below work without signing.

For local command-line verification:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer /Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift test
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild -project Polylens/Polylens.xcodeproj -scheme 'Polylens (macOS)' -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild -project Polylens/Polylens.xcodeproj -scheme 'Polylens (iOS)' -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
npm run check:webextension
npm run test:webextension
```

## Setup

Open the containing app before enabling translation:

- Enter an API key for each provider you want to use, or on macOS choose **Continue with ChatGPT** to use your ChatGPT plan.
- Add one or more saved models. Each saved model stores a provider and native model id, such as `gpt-5.4-mini`, `gemini-3-flash-preview`, `openai/gpt-5.4-mini`, or `openai/gpt-oss-20b`.
- Choose the active model in the app or from the extension popup.
- Choose a target language.
- Optionally adjust article detection and the per-page session token limit.

Provider API keys are stored locally in Keychain under service `com.kutomo.polylens.translation`. Saved models for the same provider share that provider's key. With the optional "Sync with iCloud" setting on, keys and settings also sync to your other devices through your own iCloud account.

## Runtime Behavior

The WebExtension injects `readability.js` and `content.js` into the active tab, collects visible text nodes with a `TreeWalker`, optionally narrows candidates to detected article content, groups paragraph text so translation has sentence context, preserves inline links where possible, and sends batches through Safari native messaging.

The native extension reads settings from the shared app group, resolves the active saved model to a provider and model id, reads the provider API key from Keychain, calls the provider directly, then returns translated text by segment id so the content script can replace page text while preserving leading/trailing whitespace and supporting restore.

The content script keeps originals in page memory for restore, caches translated strings during the page session, translates newly visible/lazy-loaded text while scrolling, and pauses automatic scroll translation when the configured token limit is reached. Polylens tracks token usage only; it does not estimate provider pricing or cost.

## Privacy

The extension sends visible page text directly to the selected provider only after the user triggers translation in Safari. API keys are stored in Keychain and are not exposed to the JavaScript page context. A ChatGPT sign-in is also stored in Keychain and stays on the Mac where you signed in. iCloud sync is off by default; when you turn it on, settings sync through iCloud and API keys through iCloud Keychain. Polylens does not use a developer-hosted backend.

## Third-Party Code

`WebExtension/readability.js` is Mozilla's [Readability](https://github.com/mozilla/readability), copyright Arc90 Inc, used under the Apache License 2.0. The license text is in `ThirdPartyLicenses/Readability-Apache-2.0.txt`.

## License

Polylens is released under the [MIT License](LICENSE). Third-party code keeps its own license, listed above.
