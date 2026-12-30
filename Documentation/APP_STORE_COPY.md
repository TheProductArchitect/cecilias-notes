# App Store Listing

Copy for App Store Connect. Name, subtitle and privacy policy are shared
by the iOS and Mac versions; description, keywords and What's New are
entered for each.

**Rules learned from App Review (July 2026) and the guidelines**
- No Apple product names in the name, subtitle or keywords (5.2.5, 2.3.7).
- Never write "Made for iPhone/iPad" (an Apple badge programme).
- No "hidden" or "secret" features; describe everything (2.3.1).
- No terminal commands or installs in the listing. The AI connector is
  optional and explained on the support page.
- Only claim what the app does on every device, or say "supported devices".

## App Name
```
Cecilia's Notes
```

## Subtitle
```
Write, draw, dictate notes
```

## Promotional Text
```
Write by hand, type or dictate. Organise by subject, import a PDF, ask your notes a question, or turn them into a quiz. No account needed.
```

## Description (iOS)
```
Cecilia's Notes is a calm notebook for handwriting, typing and voice. Open it and write: there is no account and no advertising.

Write and draw
  • On iPad, draw with Apple Pencil or your finger: pen, pencil, brush, marker, highlighter and crayon
  • On iPhone, read your handwriting and add typed text, photos and recordings
  • Shapes, sticky notes, photos and typed text on the same page
  • Select, move and resize what you add; undo and redo

Organise
  • Keep notebooks in subjects, pin them and tag them
  • Search across your notebooks
  • Choose from lined, dotted, grid and planner pages

Import and export
  • Open a PDF as a notebook and write on it
  • Add photos, scans and files, or send them from the share sheet
  • Export notebooks as PDF

Record and dictate
  • Record voice notes next to what you write
  • Dictate straight onto the page
  • Transcription happens on your device, where your device and language support it

Study
  • Turn notes into multiple choice, flashcard and short answer quizzes
  • Ask a question and get an answer that cites your own pages
  • Quizzes, answers and summaries need a device with Apple Intelligence

Make it yours
  • Enter your name and the app shows it on the home screen, with an icon for your initial

Private by design
  • Notes stay on your device and, if you are signed in to iCloud, in your own private iCloud
  • No tracking, no analytics, no server of ours

Optional: work with an AI assistant
  • If you use an AI assistant on your Mac, a free connector can let it read and add notes. Nothing in the app depends on it. See the support page.
```

## Description (Mac)
```
Cecilia's Notes on your desktop: type, organise and review your notebooks in a full window. There is no account and no advertising.

  • Type in a clean document view with bold, italic, lists and colour
  • Import PDFs and images, and add sticky notes and shapes
  • Record voice notes and dictate, transcribed on your Mac where your language is supported
  • Capture a quick thought from the menu bar
  • Search your notebooks, and export or print them
  • Make quizzes and ask questions about your notes on Macs with Apple Intelligence
  • Sign in to iCloud to see the same notebooks, including your handwriting, on your other devices

Notes stay on your Mac and, if you are signed in to iCloud, in your own private iCloud.
```

## Keywords
```
notebook,handwriting,sketch,pdf,annotate,quiz,flashcards,transcribe,voice,study,lecture,journal
```

## What's New (3.1)
Not shown for a first release; use it if the app is already on sale.
```
• Long dictations stay smooth from start to finish
• Recording a voice note is more reliable
• Deleted notebooks and pages stay deleted
• Search finds typed, dictated and sticky-note text
• Many stability fixes
```

## App Review Information → Notes
```
Thank you for the review of July 9. Both issues are fixed:

1. Guideline 5.2.5: the subtitle no longer mentions any Apple product.
2. Guideline 2.1(a): the crash after creating a subject, tapping the microphone and choosing "Voice note" is fixed. We repeat those exact steps in an automated test on iPhone and iPad.

No account or sign-in is needed. Useful to know:

- First launch asks for a name. It is only used to show the name on the home screen and to choose an app icon for its first letter. iOS then shows its own "You have changed the icon" message.
- Voice note: create a subject, create a notebook, tap the microphone, choose Voice note, allow the microphone.
- Background audio is used only so that a recording started by the user continues when the screen locks.
- Transcription is on-device. If the device or language does not support it, the recording is kept without a transcript.
- Quizzes, Ask and summaries need Apple Intelligence. Without it, the app says so.
- Handwriting is an iPad feature. On iPhone the app shows handwriting but does not offer drawing tools; this is by design.
- iCloud sync works when the device is signed in to iCloud and uses the user's own private iCloud.
- Local network access is used only to find the user's own nearby devices.
- "MCP" in Settings refers to an optional, free, open-source connector for people who use an AI assistant on their Mac. It is not needed to use or review the app, and the app itself sends no notes to any AI service.
```

## Reply to App Review (Resolution message)
```
Hello,

Thank you for the detailed feedback. We have uploaded version 3.1, which resolves both issues.

Guideline 5.2.5: we removed the Apple product names from the subtitle, and also from the keywords.

Guideline 2.1(a): we fixed the crash that followed the microphone button and "Voice note". The audio callback ran on the wrong thread. We now test the same steps automatically on iPhone and iPad.

Thank you for your time.
```

## Category
- Primary: **Productivity**; secondary: **Education**

## Age Rating
Answer "None" to every content question. No chat between people, no web
browsing, no advertising. Expected result: **4+**.

## App Privacy
- **Data Not Collected.** No tracking.

## URLs
- **Support**: https://venugopinath.me/cecilias-notes/support
- **Privacy policy**: https://venugopinath.me/cecilias-notes/privacy
- **Marketing** (optional): https://venugopinath.me/cecilias-notes

## Screenshots (REQUIRED, but I can't generate these)
You must provide screenshots from real devices or the simulator.
Apple requires at least:

| Device class | Resolution | Required count |
|---|---|---|
| iPhone 6.7" / 6.9" (iPhone 17 Pro Max) | 1320×2868 | 1–10 |
| iPhone 6.1" / 6.5" (iPhone 17 / iPhone 16 Pro) | 1206×2622 | optional but recommended |
| iPad Pro 13" (M-series) | 2064×2752 | 1–10 |
| iPad Pro 11" | 1668×2388 | optional |

Suggested screen captures (one per slot):
1. Library home with a few notebooks (showing the wordmark + grid)
2. An open notebook mid-stroke with the pen tool
3. Tool palette popovers (shapes + pen colour picker)
4. A PDF-imported notebook
5. The quiz builder with a notebook selected
6. The customise panel showing template variants
7. Audio recording in flight
8. Settings → cloud showing iCloud sync status

Captions follow the same rules: no Apple product names as a slogan, no
prices, and only screens the app really has.

Capture on a real device with the status bar set to clean values
(9:41 time, full battery, full signal) — use `xcrun simctl status_bar`
in the simulator.

## Submission Checklist
- [ ] Version is **3.1** and the newest 3.1 build is selected (July's
      review was of build 1.0 (3)), for iOS and for Mac.
- [ ] Subtitle, keywords, promotional text and description replaced
      with the ones above, in every language that is listed.
- [ ] Screenshots and their captions checked against the rules above.
- [ ] Mac screenshots uploaded (1280×800, 1440×900, 2560×1600 or 2880×1800).
- [ ] App Privacy, age rating, support and privacy addresses filled in.
- [ ] Review notes pasted and a phone number and email given.
- [ ] Voice note and the colour picker's eyedropper tried on a real iPad.
