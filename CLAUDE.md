# Japanese Reader (iOS) — notes for anyone working on this repo

- **`main` is the app.** Start every change from the latest `main` (currently 3.13.2, build 72).
  Do not start from older branches (`ruled-lines`, `grammar-tab`, `fix/…`, `claude/…`): they are
  snapshots of past versions, and building from one of them drops features such as the 文法 tab.
- The app has five tabs: Read, Search, Library, **文法 (Grammar)** and **物語 (Stories)**. A build without the
  Grammar or Stories tab is a regression.
- 物語 (`StoryReader.swift`) shows a web page the owner hosts (a visual-novel reader with voices and pictures).
  The app keeps only its address (`StoryLink`, pasted on the phone; never write the owner's address in this public
  repository) and runs `DictionaryPage.selectionScript` beside the page's own scripts in `selectionWorld`, so a
  selected word opens the dictionary card as in 文法 lessons. The page asks for a new link through the
  `storyApp` message (`{action: "changeLink"}`). The page's selection is tinted `StoryLook.tint` (a theme's tint can
  vanish on the page's paper); `window.__storyAppTint` tells the page so, and it stops drawing a selection of its own.
- 存到手機 (`StoryCopy.swift`): the app saves the whole story once and then reads it with no network. It takes the key
  from the page (`window.__storyKey()`), fetches the encrypted `data/files.json` and every file it lists, unlocks them
  with CryptoKit (`TOT1` + nonce + AES-GCM, as the page does) and keeps them in Application Support/Story (out of
  backups; `copy.json` holds the hashes, the site and the key, for 檢查更新, which fetches only changed files).
  `StoryFileHandler` serves them at `jpstory://story/…`; the page there gets `window.__storyLocal` (no key, no Cache
  Storage: such a page is not a secure context, so it has no `crypto.subtle` anyway). The page asks the app through
  `storyApp`: `save`, `update`, `remove`, `changeLink`; `window.__storyAppCopy` tells the page on the web that this
  app can save. The page on the web and the copy are different origins: `StoryState` copies the page's storage into
  the app whenever the page is left and gives it to a page that has an older one (numbered snapshots), so the place
  read moves both ways and survives iOS clearing web storage. Scripts run through `JPReaderEvaluateInWorld`
  (WebViewBridge.m), never the Swift WebKit overlay. Tests: `--ui-story-local-fixture` (a tiny saved story).
- 書籍 Books (`Books.swift`, Library → Books · 書籍): EPUB files picked in Files are unpacked (`EpubZip`, zlib raw inflate)
  into Application Support/Books/<id>/ (out of backups; `books.json` lists them with the place read), and every chapter
  of the reading order is joined into one page body, `book.body.html` (`BookHTML.body`: links, pictures and ids rewritten
  to that page, the book's stylesheets dropped, furigana moved to `data-r`). `BookPage` serves it at `jpbook://book/…`
  with page scripts off; the selection script and `BookHTML.positionScript` (where you are = the first paragraph on
  screen) run in `selectionWorld`. Never put a book's text in this public repository: books are imported on the phone.
- Bump `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` in `ios/project.yml` for every build the owner
  installs; the version shows at the bottom of Library.
- Builds run on GitHub Actions (`.github/workflows/ios.yml`, manual dispatch). Run it on `main`.
- Keep big SwiftUI pages in pieces. A page written as one long expression (the Appearance page with all
  its sections) gets a view type so large that building it overflows the iPhone's main-thread stack at
  launch; the simulator has a bigger stack and does not show it. Split such pages into `AnyView` groups
  and put pages behind `LazyPage` in a `NavigationLink`.
- The script in `DictionaryPage.selectionScript` is one JavaScript program: a syntax error anywhere
  (a name declared twice, say) silently disables all of it on the phone. Before shipping a change to it,
  run the changed function in a real browser against a sample page.
- The swipe back (`BackSwipe.swift`) is one UIKit recognizer per NavigationStack, installed by `BackSwipeHook`:
  `.backSwipePage()` on every page of a stack, and the Search page's hook with a `BackSwipeTarget` (Search's pages
  are not pushes). `BackSwipeRules` decides from where a finger lands (edge or page) and how it moves; scroll views
  wait for that decision. The page then slides (`PageSlide`) or curls (`PageTurn.swift`, Appearance → Going back →
  Page-turn) over a picture of the previous screen. Pictures are taken just before a screen is left (`remember` in
  the model, the tab change in `ReaderHome`, the hook when a page is pushed over). A new page pushed in a
  NavigationStack needs `.backSwipePage()`. On stack pages with the title bar showing, a slide from the very left
  edge (`BackSwipe.systemEdge`) is left to UIKit's own swipe. Areas that drag sideways themselves get `.background(BackSwipeBlocker())`.
  Do not go back to SwiftUI edge strips: they could not follow the finger or start away from the edge.
  SwiftUI takes a touch on a button or a row the moment it lands (its `UIKitResponderGestureRecognizer` starts at once),
  which would end any swipe started on a result or a settings row: such recognizers run alongside the swipe and are
  cancelled when it starts (`givesWay`); web pages keep their own. Interface tests can launch with `--ui-swipe-trace`
  and read the label of the `swipeTrace` element to see what the swipe decided (put it in failure messages).
- Do not add `CADisableMinimumFrameDurationOnPhone` to `Info.plist` (it lets the page turn run at 120 Hz;
  without it the turn runs at 60). With the key, a lesson or definition page came up blank in 3 of 12 full
  simulator test runs; without it, 0 of 9, and 0 of 4 on the code before the page turn.
- Grammar lessons in the Yohaku look go two-column (label left) by `@container (min-width:34em)` on `.wrap`
  (`YohakuWeb.grammarRules`), measured in the lesson text size, not a pixel `@media` rule: the label column is
  8.5em, so at a large text size a pixel rule left it half the screen (iPad mini at 40: 9 characters a line).
  Two columns only while the content keeps about 24 characters a line.
- The largest text size on every reading page (Read, dictionary pages, 文法, Books) is `TextResize.largest` (64).
  Big type is held to the screen width but never below the text around it (`max(1em,min(…em,12vw))`: the lesson
  title, a book's own 1.5em-and-up classes), so a word with furigana, which cannot break, still fits a phone at 64.
- `YohakuDesign` (the app-wide "current design") is set by `ReaderStyle.resolve` and read by fonts. Anything
  that only needs to look a style up passes `activate: false`; dictionary pages get their theme passed in
  (`DictionaryPage.themed`) instead of reading the global.
- The Paste buttons (Read page, Search field) are the system `PasteButton`, which iOS draws itself. On the
  owner's phone it has come out with no size (button missing) while the simulator drew it. `PasteControl`
  shows the app's own button in its place when that happens; keep new paste buttons inside it.
- In dictionary pages an `<audio>` inside an NHK `accent` box has no control: `__jpSound` (in `selectionScript`) makes the
  box itself the play button. If that script does not run, the control stays, so sound is never lost. The Search field
  (`JapaneseSearchField`) must stay shrinkable (low compression resistance); otherwise its row widens the whole page.
- The 手繪 scene themes (`ReaderTheme.scenes`, `Scenes.swift`) show pictures from `Sources/Backgrounds`, rendered by
  `ios/tools/render_scenes.py` from `ios/tools/organic-bg.js` (the same file as the desktop reader's `organic-bg.js`).
  When the desktop pictures change, copy the new file there and run the script; theme ids must match the file names.
