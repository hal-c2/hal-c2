# Sources:
#   https://github.com/pingdotgg/t3code/pull/39128
#   https://github.com/pingdotgg/t3code/pull/32196
#   https://github.com/pingdotgg/t3code/pull/37186
#   https://github.com/pingdotgg/t3code/pull/37100
#   https://github.com/pingdotgg/t3code/pull/37117
#   https://github.com/pingdotgg/t3code/pull/35902
#   https://github.com/pingdotgg/t3code/pull/32343
#   https://github.com/pingdotgg/t3code/pull/36862
#   https://github.com/pingdotgg/t3code/pull/29822
#   https://github.com/pingdotgg/t3code/pull/21276
#   https://github.com/pingdotgg/t3code/pull/27850
#   https://github.com/pingdotgg/t3code/pull/18388
#   https://github.com/pingdotgg/t3code/pull/19241
#   https://github.com/pingdotgg/t3code/pull/16729
#   https://github.com/pingdotgg/t3code/pull/15047
#   https://github.com/pingdotgg/t3code/pull/24268
#   https://github.com/pingdotgg/t3code/pull/25156
#   https://github.com/pingdotgg/t3code/pull/24270
#   https://github.com/pingdotgg/t3code/pull/19463
#   apps/mobile/src/features/files/ (tree, search, previews, copy, save or share, attachments)
#   apps/mobile/src/features/files/ThreadFilesRouteScreen.tsx
#   apps/mobile/src/features/files/FileTreeBrowser.tsx
#   apps/mobile/src/features/files/SourceFileSurface.tsx
#   apps/mobile/src/components/FilePreview.tsx, apps/mobile/src/lib/attachmentDownload.ts (documents opened in another app)
#   apps/mobile/src/lib/attachmentDocument.ts, localAttachmentPreview.ts, composerAttachmentFiles.ts, composerAttachmentPreviewRetention.ts, mediaActions.ts (source reads, draft copies, share in progress)
#   apps/mobile/src/components/MediaVideoPlayer.tsx, VideoAttachmentTile.tsx, VideoThumbnailImage.tsx, MediaSourceCaption.tsx, apps/mobile/src/lib/videoThumbnails.ts (video stills and playback)
#   apps/mobile/src/components/VideoPreviewModal.tsx, VideoPreviewModal.ios.tsx (full-screen video preview, loading, failure, closing)
#   apps/mobile/src/components/FilePreviewModal.tsx, FilePreview.tsx, FilePreview.ios.tsx, MediaImagePreview.tsx (full-screen picture and document preview)
#   apps/mobile/src/components/AudioFilePreview.tsx (audio controls)
#   docs/internals/mobile-navigation.md (AVKit video, Quick Look previews)
#   apps/mobile/modules/hal-c2-native-controls/ios/HalC2NativeVideoPresentation.swift (audio session while a video is open)
#   https://github.com/pingdotgg/t3code/pull/21894
#   https://github.com/pingdotgg/t3code/pull/30929
#   https://github.com/pingdotgg/t3code/pull/29044
#   https://github.com/pingdotgg/t3code/pull/31286
#   https://github.com/pingdotgg/t3code/pull/33570
#   https://github.com/pingdotgg/t3code/pull/33223
#   https://github.com/pingdotgg/t3code/pull/32994
#   https://github.com/pingdotgg/t3code/pull/27671
#   https://github.com/pingdotgg/t3code/pull/33218
# Workspace files are specified in features/source-control/ and the files domain. This file
# covers browsing and previewing them on a phone.

Feature: Browsing a thread's files on a phone
  The user can browse and search the thread's workspace, read files with a sensible
  preview, and hand them to other apps.

  Background:
    Given the phone is paired with "My MacBook"
    And the user is in the thread "Fix checkout"

  @backlog @mobile @priority-high
  Scenario: The user browses the workspace tree
    When the user opens the thread's files
    Then the top-level folders and files of the workspace are listed
    When the user opens the folder "src"
    Then the files in "src" are listed

  @backlog @mobile
  Scenario: Folders are listed before files and numbers sort naturally
    Given the workspace has the folder "docs" and the files "part2.md", "part10.md" and "README.md"
    When the user opens the thread's files
    Then "docs" is listed before the files
    And "part2.md" is listed before "part10.md"
  # Upstream #21276: a folder that held too many entries made the tree fail instead of listing them.
  @backlog @mobile @priority-low
  Scenario: A folder of 200,000 files lists every one
    Given the workspace folder "data" holds 200,000 files
    When the user opens the folder "data"
    Then every file in "data" is listed, in order


  @backlog @mobile
  Scenario: Top-level folders start open and deeper folders start closed
    Given the workspace has "src/lib/util.ts"
    When the user opens the thread's files
    Then the contents of "src" are listed
    And the contents of "src/lib" are not listed until the user opens it

  @backlog @mobile
  Scenario: Files the project ignores are shown less prominently
    Given the workspace has an ignored folder "dist"
    When the user opens the thread's files
    Then "dist" is listed in a quieter style than the other folders

  @backlog @mobile
  Scenario: The user searches the workspace by file name
    When the user searches files for "cart"
    Then "src/cart.ts" is listed

  # Upstream #18388: the phone lists exactly the files the MC's search returned, typos and all,
  # instead of filtering them again by its own rules; how the MC matches is files/search.feature.
  @mobile
  Scenario Outline: A file search lists the files the MC's search found
    Given the workspace has "src/cartTotal.ts"
    When the user searches files for "<query>"
    Then "src/cartTotal.ts" is listed

    Examples:
      | query       |
      | cart total  |
      | total       |
      | src cart    |
      | crttl       |
      | cart totla  |

  @backlog @mobile
  Scenario: A search lists the folders around each match
    Given the workspace has "src/lib/cart.ts"
    When the user searches files for "cart"
    Then "src", "src/lib" and "src/lib/cart.ts" are listed
    And folders that hold no match are not listed

  # Upstream #18388: the phone no longer filters the MC's matches with its own stricter rules,
  # so it no longer requires every word to match.
  @backlog @mobile @priority-low
  Scenario: A file search lists nothing the MC's search did not return
    Given the phone has listed "src/price.ts" before
    When the user searches files for "cart" and the MC's search does not return "src/price.ts"
    Then "src/price.ts" is not listed

  @backlog @mobile @priority-low
  Scenario: A search that matches too many files asks for a narrower one
    Given more than 200 files in the workspace match "a"
    When the user searches files for "a"
    Then the first 200 matches are listed
    And the user is told more results are available and to refine the search

  @backlog @mobile
  Scenario: A search that matches nothing says so
    When the user searches files for "zzzz"
    Then the user is told no files were found and to try a different search

  @backlog @mobile
  Scenario: A file tree that cannot be loaded can be tried again
    Given listing the workspace fails
    When the user opens the thread's files
    Then the user is told files are unavailable
    When the user chooses to try again
    Then the workspace tree is listed

  @backlog @mobile
  Scenario: The user refreshes the file tree
    Given the agent has created "src/tax.ts" since the tree was loaded
    When the user refreshes the files
    Then "src/tax.ts" is listed

  # Upstream #27850: a text file waited for its details before its contents were asked for, two
  # round trips one after the other over Tailscale.
  @backlog @mobile @priority-low
  Scenario: Opening a text file asks for its details and contents together
    When the user opens "src/tax.ts" for the first time
    Then the phone asks the MC for its details and its contents at once
    And a picture still waits for its details before it is fetched
    And a folder opened this way shows its listing, not an error

  # Upstream #24270: a file tree kept its loads and errors across workspace switches.
  @backlog @mobile
  Scenario: Each workspace keeps its own file tree
    Given the files of "Fix checkout" are still loading
    When the user opens the files of a thread in another workspace
    Then that workspace's tree is listed, with nothing from "Fix checkout"
    And an error listing "Fix checkout" does not show in the other workspace

  @backlog @mobile
  Scenario: An empty workspace says so
    Given the thread's workspace has no files
    When the user opens the thread's files
    Then the user is told the workspace is empty

  @backlog @mobile
  Scenario: A thread without a workspace cannot show files
    Given the thread has no active workspace
    When the user opens the thread's files
    Then the user is told files are unavailable because there is no workspace

  @mobile
  Scenario Outline: The user switches how a file is shown
    Given the user opened "<file>"
    When the user shows it as <view>
    Then the file is shown as <view>

    Examples:
      | file        | view     |
      | README.md   | preview  |
      | README.md   | source   |
      | prices.csv  | table    |
      | prices.csv  | source   |

  @mobile @priority-low
  Scenario: The user toggles word wrap
    Given the user opened a source file with long lines
    When the user turns word wrap on
    Then long lines wrap
    When the user turns word wrap off
    Then long lines scroll sideways

  # Upstream #25156: with word wrap on, a link to a line far down a file crashed the app.
  @backlog @mobile @priority-high
  Scenario: A link to a line far down a wrapped file opens at that line
    Given word wrap is on
    And "model.py" has 1,200 lines, many of them long
    When the user opens a link to "model.py" line 900
    Then "model.py" opens with line 900 in view
    And dragging the file before it gets there leaves it where the user dragged it

  @mobile
  Scenario Outline: Media files open in a native preview
    When the user opens "<file>"
    Then "<file>" is shown as <preview>

    Examples:
      | file       | preview                 |
      | shot.png   | an image                |
      | demo.mp4   | a playable video        |
      | spec.pdf   | a PDF                   |
      | index.html | a web page              |

  @backlog @mobile @priority-low
  Scenario: A file too large to load fully is marked partial
    When the user opens a very large log file
    Then the start of the file is shown
    And the user is told it is a partial file

  @backlog @mobile @priority-low
  Scenario: Copying a partial file copies only what was loaded and says so
    Given the user opened a very large log file
    When the user opens the file's actions
    Then the user is offered to copy the preview and not the contents
    When the user copies the preview
    Then the loaded part of the file is on the clipboard

  @backlog @mobile
  Scenario: A large table shows only its first rows and columns
    Given "prices.csv" has more than 100 rows and more than 30 columns
    When the user shows it as a table
    Then the first 100 rows and 30 columns are shown
    And the user is told the table is limited and that the source shows the rest

  @backlog @mobile
  Scenario: A PDF can be opened full screen
    Given the user opened "spec.pdf"
    When the user chooses to open the PDF
    Then "spec.pdf" is shown full screen

  @backlog @mobile
  Scenario: A web page file can be opened in the phone's browser
    Given the user opened "index.html"
    When the user chooses to open it in the browser
    Then "index.html" opens in the phone's browser

  @backlog @mobile
  Scenario Outline: A preview that cannot be drawn says why instead of staying blank
    Given the user opened "<file>"
    When the phone cannot draw it
    Then the user is told "<title>"

    Examples:
      | file       | title               |
      | shot.png   | Image unavailable   |
      | index.html | Preview failed      |

  @backlog @mobile @priority-low
  Scenario: A picture can be opened full screen from its preview
    Given the user opened "shot.png"
    When the user taps the picture
    Then "shot.png" is shown full screen

  @backlog @mobile @priority-low
  Scenario: Touching and holding a picture offers its media actions
    Given the user opened "shot.png"
    When the user touches and holds the picture
    Then the user is offered the actions for the picture

  @backlog @mobile @priority-low
  Scenario: A Markdown preview shows images that sit next to the file
    Given "docs/guide.md" embeds the picture "diagram.png" from its own folder
    When the user opens "docs/guide.md" as a preview
    Then the picture is shown in the preview

  @backlog @mobile @priority-low
  Scenario: A Markdown preview says when an image cannot be shown
    Given "docs/guide.md" embeds a picture that cannot be read
    When the user opens "docs/guide.md" as a preview
    Then the preview says the image is unavailable with its description

  @backlog @mobile @priority-low
  Scenario: A link in a Markdown preview opens outside the app
    Given "docs/guide.md" links to "https://example.com"
    When the user opens "docs/guide.md" as a preview
    And the user follows the link
    Then "https://example.com" opens in the phone's browser

  @mobile
  Scenario Outline: A file opens in the view that suits it
    When the user opens "<file>"
    Then it is shown as <view>

    Examples:
      | file        | view    |
      | index.html  | preview |
      | shot.png    | preview |
      | demo.mp4    | preview |
      | song.mp3    | preview |
      | src/cart.ts | source  |

  @backlog @mobile
  Scenario: A draft attachment can be read before the message is sent
    Given the draft for "Fix checkout" has the attached file "notes.md"
    When the user opens the attachment
    Then "notes.md" is shown as a preview with its size and that it is a draft attachment
    And the user can switch to its source and turn word wrap on

  @backlog @mobile @priority-low
  Scenario: A draft attachment too large to load fully is marked partial
    Given the draft has an attached text file larger than 1 MB
    When the user opens the attachment
    Then the first megabyte is shown
    And the user is told the preview is limited and to save or share the file to read it in full

  @backlog @mobile
  Scenario: A draft attachment that cannot be previewed offers to save or share it
    Given the draft has an attached file the phone cannot preview
    When the user opens the attachment
    Then the user is told there is no preview for this file
    And the user is offered to save or share it

  # Upstream #19463: the desktop browsed ZIP attachments; the phone only offered to save them.
  @backlog @mobile
  Scenario: A ZIP attachment opens as a folder tree
    Given a message has the attached archive "logs.zip"
    When the user opens the attachment
    Then its folders and files are listed and can be filtered
    When the user opens a text file or picture in it
    Then that entry is shown in the usual preview
    And the user can save that entry or add it to the composer

  # Upstream #19463
  @backlog @mobile @priority-low
  Scenario Outline: A ZIP attachment too big to read offers to save it instead
    Given a message has an attached archive <limit>
    When the user opens the attachment
    Then the user is told why the archive cannot be browsed
    And the user is offered to save the archive

    Examples:
      | limit                            |
      | larger than 50 MB                |
      | holding more than 2,048 entries  |
      | that unpacks far beyond its size |

  # Upstream #19463
  @backlog @mobile @priority-low
  Scenario: An entry too large to preview in a ZIP attachment can still be saved
    Given the archive "logs.zip" holds a 12 MB text file
    When the user opens that entry
    Then the user is told it is too large to preview
    And the user can save it

  @backlog @mobile
  Scenario: A draft attachment can be removed from the draft where it is read
    Given the user opened a draft attachment "notes.md"
    When the user removes it from the draft
    Then "notes.md" is no longer attached to the draft

  @backlog @mobile
  Scenario: A draft attachment can be opened in the phone's own file viewer
    Given the user opened a draft attachment "notes.pdf"
    When the user chooses to open it in the file viewer
    Then "notes.pdf" opens in the phone's file viewer

  @backlog @mobile
  Scenario: A document the phone cannot open says so
    Given the user opened a PDF attachment
    When the phone cannot open the document
    Then the user is told the document could not be opened

  @mobile
  Scenario Outline: The user copies from a file
    Given the user opened "src/cart.ts"
    When the user copies the <what>
    Then the <what> is on the clipboard

    Examples:
      | what          |
      | contents      |
      | path          |

  @backlog @mobile
  Scenario: A file with no preview offers to save or share it
    When the user opens a file the phone cannot preview
    Then the user is told there is no preview for this file
    And the user is offered to save or share it

  @backlog @mobile
  Scenario: A document opens in another app on Android while it is being fetched
    Given the phone is an Android phone
    When the user opens "report.pdf" from a thread
    Then the user is told the document is opening
    And the user can cancel before it opens
    And "report.pdf" opens in the app the phone uses for PDFs

  @backlog @mobile
  Scenario Outline: A document that cannot be opened says why
    Given the phone is an Android phone
    When the user opens "report.docx" from a thread and <problem>
    Then the user is told "<message>"

    Examples:
      | problem                                  | message                                                                            |
      | no app on the phone can show that format | No app on this device can show this format. Save or share it to open it elsewhere. |
      | the file cannot be fetched or shown      | The file could not be opened. Check the connection and try again.                  |

  @backlog @mobile
  Scenario: A file deleted by the agent says it no longer exists
    Given the user opened "src/old.ts"
    When the agent deletes "src/old.ts"
    And the user refreshes the file
    Then the user is told the file no longer exists

  @backlog @mobile
  Scenario: A file that cannot be read can be tried again
    Given "src/cart.ts" cannot be read because "My MacBook" answered with an error
    When the user opens "src/cart.ts"
    Then the user is told the preview is unavailable because the file may be missing, unsupported or unavailable
    When the user chooses to try again
    Then "src/cart.ts" is read again

  @backlog @mobile
  Scenario: Files seen before are browsable offline
    Given the user browsed "src" earlier
    And "My MacBook" is unreachable
    When the user opens the thread's files
    Then the last known tree for "src" is shown

  @backlog @mobile @priority-low
  Scenario: Source code stays readable when it cannot be coloured
    Given colouring "src/cart.ts" fails
    When the user opens "src/cart.ts"
    Then the lines of "src/cart.ts" are shown without colour

  # Upstream #16729: the file was coloured in pieces that each forgot the one before.
  @backlog @mobile @priority-low
  Scenario: A long source file keeps a multi-line comment's colour all the way through
    Given "src/cart.ts" has 4,000 lines and a block comment spanning lines 195 to 210
    When the user opens "src/cart.ts"
    Then every line of the block comment is coloured as a comment
    And the code after it is coloured as TypeScript

  @backlog @mobile @priority-low
  Scenario: Reopening a source file within minutes does not colour it again
    Given the user read "src/cart.ts" a minute ago
    When the user opens "src/cart.ts" again
    Then it is shown coloured without waiting

  @backlog @mobile @priority-low
  Scenario: A file is read ahead while the user lingers on it in the tree
    Given the user is looking at the file tree
    When the user presses a source file in the tree
    Then the file is read before the preview opens
    And pressing it again while it is being read does not read it twice

  @backlog @mobile @priority-low
  Scenario: Pictures, videos and web pages are not read ahead
    Given the user is looking at the file tree
    When the user presses "shot.png" in the tree
    Then nothing is read until the preview opens

  @backlog @mobile @priority-low
  Scenario: A very large file is not coloured ahead of time
    Given "src/big.ts" is larger than 256 KB
    When the user presses it in the tree
    Then the file is read ahead without being coloured

  @backlog @mobile @priority-low
  Scenario: Selecting text in a very large file keeps all of it selectable
    Given the user opened a text attachment with thousands of tokens
    When the user selects text in it
    Then every line, including the line breaks, can be selected

  @backlog @mobile @priority-low
  Scenario: On a tablet the files stay beside the file being read
    Given the phone is a tablet wide enough for a sidebar
    When the user opens "src/cart.ts" and then picks "src/price.ts" in the files list
    Then "src/price.ts" replaces "src/cart.ts" in the same screen
    And going back returns to the thread in one step

  @backlog @mobile @priority-low
  Scenario: The file navigator can be hidden and shown on a tablet
    Given the phone is a tablet wide enough for a sidebar
    And the user is reading "src/cart.ts"
    When the user hides the file navigator
    Then only the file is shown
    When the user shows the file navigator
    Then the files list is shown beside the file

  @backlog @mobile
  Scenario: A file can lead straight back to the chat
    Given the user opened "src/cart.ts" from a link in the thread
    When the user returns to the chat
    Then the thread "Fix checkout" is shown

  @backlog @mobile
  Scenario: The user adds a file to the draft from the files browser
    Given the user opened "src/cart.ts"
    When the user adds it to the message
    Then the draft mentions "src/cart.ts"

  @backlog @mobile @priority-high
  Scenario: A file link with a line opens the file at that line
    When the user follows a link to "src/cart.ts" line 42 in "Fix checkout"
    Then "src/cart.ts" is shown at line 42

  @backlog @mobile
  Scenario: A link to a file outside the workspace opens it on its own
    Given the agent's reply links to "/home/sam/notes/todo.txt" on "My MacBook"
    When the user follows the link
    Then "todo.txt" is shown with its directory as the subtitle and not under the project
    And the file cannot be added to the draft as a workspace file

  @backlog @mobile
  Scenario Outline: A link whose path cannot be a workspace file is refused
    When the user follows a link to "<path>" in "Fix checkout"
    Then the user is told the file path is invalid

    Examples:
      | path             |
      | ../secrets.txt   |
      | ~/notes/todo.txt |

  @backlog @mobile
  Scenario: An absolute link inside the workspace opens as the workspace file
    Given the workspace of "Fix checkout" is "/home/sam/shop"
    When the user follows a link to "/home/sam/shop/src/cart.ts"
    Then "src/cart.ts" is shown from the thread's workspace

  @backlog @mobile
  Scenario: A new task's project files can be browsed before the thread exists
    Given the user is writing a new task for the project "shop" and has not sent it
    When the user opens the project's files
    Then the files of "shop" are listed
    And a file can be added to the new task's draft from there

  @backlog @mobile @priority-low
  Scenario: A video preview keeps playing when its link would expire
    Given the user is watching "demo.mp4"
    When the time-limited link the video was loaded from expires
    Then the video keeps playing

  # Upstream #37186: a portrait video in a pull request was sometimes shown zoomed in and cropped.
  @backlog @mobile @priority-low
  Scenario: A portrait video in a pull request shows its whole frame before it plays
    Given the description of pull request 42 has a portrait video
    When the user opens pull request 42 on the phone, and again after going back
    Then each time the video's still picture is shown whole, not cropped to fill its space

  # Upstream #21894: a portrait video was boxed into a wide frame in the file preview.
  @backlog @mobile @priority-low
  Scenario: A video preview takes the video's own shape
    Given "shop" holds the portrait video "clip.mp4"
    When the user previews "clip.mp4" from the project's files
    Then its still and its playback are shown upright at the video's own proportions

  @backlog @mobile @priority-low
  Scenario: A video that cannot be played says so and offers to save or share it
    When the user opens "demo.mp4"
    And the phone cannot play the video
    Then the user is told the video could not be played
    And the user is offered to save or share it

  @backlog @mobile @priority-low
  Scenario: The user saves a picture or video from the files browser to the photo library
    Given the user opened "shot.png"
    When the user saves the file to the photo library
    Then "shot.png" is in the phone's photo library

  @backlog @mobile @priority-low
  Scenario: Saving to the photo library asks for permission and says so when refused
    Given the user opened "shot.png"
    And the phone has not allowed HAL-C2 to add to the photo library
    When the user saves the file to the photo library
    Then the user is asked to allow HAL-C2 to add to the photo library
    When the user refuses
    Then the user is told the file was not saved

  @backlog @mobile
  Scenario: A web page whose source cannot be read as text still shows the page
    Given the user opened "report.html" and it is shown as a page
    When the user switches to its source and the file is not text the phone can read
    Then the user is told the file could not be read
    When the user switches back to the page
    Then the page is shown again

  @backlog @mobile @priority-low
  Scenario: Showing the source of a file opened a while ago still works
    Given the user opened "README.md" from a thread and left it open until its link expired
    When the user switches to its source
    Then the source is shown

  @backlog @mobile
  Scenario: A draft attachment whose copy has gone missing says to attach it again
    Given the draft has the attached file "notes.md"
    And the phone no longer holds the copy of "notes.md" that the draft kept
    When the user opens the attachment
    Then the user is told the attachment is no longer available and to attach the file again

  @backlog @mobile
  Scenario: A draft attachment is still found after the app was updated
    Given the draft has the attached file "notes.md"
    And the app was updated and the phone moved the app's storage
    When the user opens the attachment
    Then "notes.md" is shown

  @backlog @mobile
  Scenario: A draft attachment stays readable while it is being shown or shared
    Given the user is sharing the draft attachment "notes.md" out
    When the user removes "notes.md" from the draft
    Then the other app still receives "notes.md"
    And the phone's copy is removed once the share has finished

  @backlog @mobile @priority-low
  Scenario: A share that is already opening is not started a second time
    Given the user chose to save or share "report.pdf"
    When the user chooses it again before the share sheet has opened
    Then the share sheet opens once
    And the choice reads that the share sheet is opening

  @backlog @mobile @priority-low
  Scenario: Leaving a file stops a share that has not opened yet
    Given the user chose to save or share "report.pdf"
    When the user leaves the file before the share sheet has opened
    Then no share sheet opens
    And the user is not told the share failed

  @backlog @mobile @priority-low
  Scenario: A video shows its first frame and a play mark before it plays
    Given a message carries the video "demo.mp4"
    Then the message shows a still of the video's first frame with a play mark and the name "demo.mp4"
    And the video has not started loading

  # Upstream #32196: a link renewed while a video's still was being made started it over, and a
  # still asked for too early on an iPhone came back black.
  @backlog @mobile @priority-low
  Scenario: A video's still appears although its link is renewed meanwhile
    Given a pull request's description holds three attached videos
    And their links are renewed every second
    When the user opens it on the phone
    Then each video shows a still of its first frame, none of them black
    And a video whose still cannot be made within 15 seconds does not hold up the next one

  @backlog @mobile @priority-low
  Scenario: Video stills are made one at a time and kept for the next look
    Given a thread has several videos
    When the user scrolls through them
    Then the stills are made one after another
    When the user scrolls back to a video already shown
    Then its still appears again without being made twice

  @backlog @mobile @priority-low
  Scenario: A video that is slow to answer does not hold up the others
    Given one video is on an environment that cannot be reached
    And another video is on an environment that answers
    When the user scrolls through them
    Then the other video's still appears
    And the unreachable video is shown without a still and can still be tried

  @backlog @mobile @priority-low
  Scenario: A video still is not made while its screen is behind another
    Given a thread has a video
    When the user opens a file over the thread
    Then no still is made for the thread's video until the thread is shown again

  @backlog @mobile @priority-low
  Scenario: A video pauses when the user leaves its screen
    Given the user is watching "demo.mp4"
    When the user opens another screen
    Then the video is paused

  @backlog @mobile @priority-low
  Scenario: A video pauses when the app is not in front
    Given the user is watching "demo.mp4" in the thread
    When the user switches to another app
    Then the video is paused

  # Upstream #24268: a video kept playing after its thread or pull request section left the screen.
  @backlog @mobile @priority-low
  Scenario Outline: A video pauses when the content it is in is no longer shown
    Given the user is watching "demo.mp4" in <place>
    When the user <leaves>
    Then the video is paused
    When the user comes back
    Then the video is still paused where it stopped

    Examples:
      | place                                  | leaves                                    |
      | the thread "Checkout"                  | opens another thread                      |
      | a section of pull request 42           | switches to another section of pull request 42 |

  @backlog @mobile @priority-low
  Scenario: A video shown full screen is not paused by the phone's own full-screen view
    Given the user is watching "demo.mp4" in the phone's full-screen player
    When the phone hands the app to its full-screen player
    Then the video keeps playing

  @backlog @mobile @priority-low
  Scenario: A video pauses while its share sheet is opening
    Given the user is watching "demo.mp4"
    When the user chooses to save or share it
    Then the video is paused until the share sheet is dismissed

  @backlog @mobile @priority-low
  Scenario: A video that stopped working can be tried again
    Given the user opened "demo.mp4" and the phone cannot play it
    Then the user is told "Video unavailable"
    When the user chooses "Retry"
    Then the video is asked for again with a fresh link

  @backlog @mobile @priority-low
  Scenario: A video waiting for its link shows that it is loading
    Given the link for "demo.mp4" is still being fetched
    Then the video shows that it is loading
    And the play mark appears once the link arrives

  @backlog @mobile @priority-low
  Scenario: A picture or video's original reference can be read and selected
    Given the user opened an image from "https://example.com/very/long/path/logo.png" full screen
    Then the address is shown under the picture
    And the address can be selected
    And a long address scrolls instead of pushing the picture away

  @backlog @mobile @priority-low
  Scenario: An audio file shows its position and length
    Given the user opened "theme.mp3"
    Then the position and the length of the audio are shown as minutes and seconds
    And the controls are unavailable until the audio has loaded

  @backlog @mobile @priority-low
  Scenario Outline: Audio can be skipped by fifteen seconds
    Given the user opened "theme.mp3" and it is <where>
    When the user chooses "<control>"
    Then the audio moves <result>

    Examples:
      | where                 | control            | result                           |
      | 40 seconds in         | Back 15 seconds    | to 25 seconds in                 |
      | 5 seconds in          | Back 15 seconds    | to the start                     |
      | 10 seconds from its end | Forward 15 seconds | to its end                     |

  @backlog @mobile @priority-low
  Scenario: Playing audio that has finished plays it again from the start
    Given the user listened to "theme.mp3" to its end
    When the user chooses to play
    Then the audio plays from the start

  @backlog @mobile @priority-low
  Scenario: Audio that cannot be played says so and can be tried again
    Given the phone cannot play "theme.mp3"
    Then the user is told the audio could not be played and to try again or save it to open in another app
    When the user chooses to try again
    Then the audio is loaded again

  @backlog @mobile @priority-low
  Scenario: A video opened full screen says it is loading until its link is ready
    Given a message carries the video "demo.mp4" on "My MacBook"
    When the user opens the video full screen before its link is ready
    Then the preview shows its name and that the video is loading
    When the link is ready
    Then the video starts playing

  @backlog @mobile @priority-low
  Scenario: A video's preview closes when the user leaves its screen
    Given the user is watching "demo.mp4" full screen
    When the app moves to another screen
    Then the video preview closes

  @backlog @mobile @priority-low
  Scenario: A video the environment cannot be reached for says to reconnect
    Given "My MacBook" is not connected
    When the user opens "demo.mp4" from a message in a thread on "My MacBook"
    Then the user is told to reconnect to the environment and open the video again
    And the preview closes

  @backlog @mobile @priority-low
  Scenario: A draft video that cannot be read says why in its preview
    Given the draft carries a video whose file can no longer be read
    When the user opens the draft video
    Then the preview says the video could not be loaded
    And the preview still offers to close

  @backlog @mobile @priority-low
  Scenario: A full-screen video can be saved or shared from its preview
    Given the user is watching "demo.mp4" full screen
    When the user chooses "Save or share video"
    Then the share sheet opens for the video
    And the choice is not offered again until the share sheet is dismissed

  @backlog @mobile @priority-low
  Scenario: A video's sound plays with the phone on silent
    Given the phone's ringer is switched to silent
    When the user watches "demo.mp4" full screen
    Then the video's sound plays

  @backlog @mobile @priority-low
  Scenario: Closing a video leaves other audio as it was
    Given music from another app is playing
    When the user watches "demo.mp4" full screen and closes it
    Then the music is still playing

  @backlog @mobile @priority-low
  Scenario: A full-screen picture can be zoomed and swiped away
    Given the user is looking at "shot.png" full screen
    When the user double taps the picture
    Then the picture zooms in
    When the user swipes the picture away
    Then the full-screen picture closes

  # Upstream #37100: on iOS a picture opened only after the whole file had downloaded.
  @backlog @mobile
  Scenario: A tapped picture opens at once with what the conversation already shows
    Given a reply shows a small version of "wide.png" and the original is slow to download
    When the user taps the picture
    Then it opens full screen at once from the small version
    And it sharpens when the original has arrived
    And saving and sharing are offered only once the original is there

  # Upstream #37100: on iOS a short drag left a wide picture off centre instead of closing it or letting it go back.
  @backlog @mobile @priority-low
  Scenario: Dragging a full-screen picture down closes it or lets it go back
    Given the user is looking at a wide picture full screen, not zoomed in
    When the user drags it down a little and lets go
    Then the picture is back in the centre
    When the user drags it far down and lets go
    Then it closes into its place in the conversation
    And while a picture is zoomed in the same drag moves the picture instead

  # Upstream #39128: on Android a missing picture kept the whole gallery from opening.
  # Upstream #37100: on iOS a page that fails shows a message with Try Again and the other pages keep working.
  # Upstream #29044: on iOS a tapped image of a pull request waited for every other image of
  # the gallery to download, with nothing to show or close meanwhile.
  @backlog @mobile
  Scenario: A tapped picture opens while the rest of its gallery loads
    Given a pull request shows 24 pictures and one of them is slow to download
    When the user taps another of its pictures
    Then that picture opens full screen at once
    And a picture still loading shows a loading page that can be closed
    And a picture that failed to load shows its error on its own page, leaving the others viewable

  # Upstream #37117: a picture on consecutive lines of a reply opened alone, with no way to the others.
  @backlog @mobile
  Scenario: Pictures on consecutive lines of a reply open as one gallery
    Given a reply lists three pictures on lines with no blank line between them
    When the user taps the second picture
    Then it opens full screen and a swipe shows the first or the third

  # Upstream #15047: on Android swipe-to-close took the pinch, so pinch wins there and the
  # picture closes with its close button or Back.
  @backlog @mobile @priority-low
  Scenario: On Android a full-screen picture zooms with a pinch
    Given the user is looking at "shot.png" full screen on an Android phone
    When the user pinches the picture apart
    Then the picture zooms in
    And swiping does not close the picture, but its close button and Back do

  # Upstream #30929: a very wide picture fitted as a thin strip, and a pinch starting beside the strip did nothing.
  @backlog @mobile @priority-low
  Scenario: A pinch anywhere on the viewer zooms a very wide picture
    Given the user is looking at a 16000 by 900 picture full screen
    When the user pinches apart starting in the space above and below the picture
    Then the picture zooms in
    But a pinch while the picture is still loading does nothing until it has loaded

  # Upstream #19241: the Android image viewer keeps panning after an interrupted pinch.
  @backlog @mobile @priority-low
  Scenario: A zoomed picture still pans after a pinch was interrupted
    Given the user is zooming a full-screen picture with a pinch
    When one finger leaves the screen before the other
    Then the user can still drag the zoomed picture around

  @backlog @mobile @priority-low
  Scenario: A full-screen picture's name and media actions stay above it
    Given the user is looking at "shot.png" full screen
    Then the name "shot.png" is shown above the picture
    And the media actions and a button to close the picture are shown beside it

  @backlog @mobile
  Scenario: A file preview asks for a fresh link before it is handed to the phone's viewer
    Given the user opened "report.pdf" from a thread after the app was suspended for a long time
    When the preview is about to open
    Then the file's link is renewed first
    And "report.pdf" opens from the renewed link

  @backlog @mobile
  Scenario: A file preview that cannot get its link says to reconnect
    Given "My MacBook" is not connected
    When the user opens "report.pdf" from a thread on "My MacBook"
    Then the user is told "Could not open preview" and to reconnect to the environment and try again
    And the preview closes

  @backlog @mobile
  Scenario: A file preview closes when its screen is no longer the one in front
    Given the user opened a file preview from a thread
    When the user moves to another screen
    Then the preview closes

  # Upstream #31286: selecting text in a file preview only worked within one line.
  @backlog @mobile
  Scenario: A long press on a preview line selects text across the whole file
    Given the user is previewing "src/cart.ts" at line 40
    When the user long-presses line 40
    Then the whole file opens as one selectable text scrolled to line 40
    And the user can select text across several lines and copy it
    When the user goes back
    Then the preview shows line 40 again

  # Upstream #33570: Android's PDF preview had no double-tap zoom and a slight drag missed a link.
  @backlog @mobile @priority-low
  Scenario: A PDF preview on Android zooms on double-tap and forgives a shaky link tap
    Given the user is previewing "manual.pdf" on Android
    When the user double-taps the page
    Then the page zooms in where the user tapped
    When the user double-taps it again
    Then the page zooms back out
    When the user taps a link and their finger moves a little
    Then the link still opens
  # Upstream #33223: on Android the Files sheet moved instead of scrolling the tree.
  @backlog @mobile @priority-low
  Scenario: The files sheet scrolls its tree on Android
    Given the files sheet shows a tree longer than the screen
    When the user drags up inside the tree
    Then the tree scrolls and the sheet stays where it is

  # Upstream #32994: a file preview that could not be found did not say which path was checked.
  @backlog @mobile @priority-low
  Scenario: A missing file's preview names the path it checked
    When the user opens a link to "src/missing.ts", which does not exist
    Then the preview says the file was not found at the path it checked
  # Upstream #27671: flicking an HTML file preview on iOS stopped abruptly when the finger lifted
  # instead of coasting with normal deceleration momentum.
  @backlog @mobile @priority-low
  Scenario: HTML file previews on iOS keep normal flick scroll momentum
    Given the user opens a long HTML file preview on iOS
    When the user flicks to scroll down
    Then the preview coasts smoothly with normal iOS scroll deceleration instead of stopping dead

  # Upstream #35902: Files search no longer carries into another workspace.
  @backlog @mobile
  Scenario: Files search belongs to one workspace
    When the user searches Files and switches to another machine or working directory
    Then the new workspace opens with an empty query and unfiltered files

  # Upstream #32343: an HTML preview can play video inline on iPhone.
  @backlog @mobile @priority-low
  Scenario: An HTML preview can play video inline on iPhone
    Given a local HTML page requests inline video playback
    When the user plays it in the iPhone file preview
    Then the page's own playback controls remain available

  # Upstream #33218: iOS Source view for files without a Preview mode did not allow selecting a span of text across lines.
  @backlog @mobile
  Scenario: A user can select a span of text in a file's Source view on iOS
    Given the user opens a source code, JSON or YAML file in Source view on iOS
    When the user long-presses and drags across lines of text
    Then the user can select and copy part of the file's text across lines

  # Upstream #36862: opening a slow-loading chat image on iOS pushed a blank Quick Look page that
  # broke paging and dismissal and swallowed the first tap after closing.
  @backlog @mobile
  Scenario: The iOS image viewer still pages and dismisses cleanly after a slow open
    Given a message contains multiple images on iOS and downloading the tapped image takes longer than 250 ms
    When the user taps an image thumbnail to open the image viewer
    Then a loading indicator appears over the thumbnail until the file is ready on disk
    And once opened, the image viewer pages cleanly across sibling images and dismisses reliably
    And tapping a thumbnail immediately after closing the viewer opens it again without losing the tap

  # Upstream #29822: mobile's workspace file viewer only offered Markdown preview for .md and .mdx,
  # missing .markdown, .mdown and .mkd.
  @backlog @mobile @priority-low
  Scenario Outline: Mobile offers Markdown preview for alternate Markdown file extensions
    Given the workspace contains "<file>"
    When the user opens "<file>" in the mobile file viewer
    Then Markdown Preview mode is offered while Source remains the default mode

    Examples:
      | file            |
      | notes.markdown  |
      | guide.mdown     |
      | readme.mkd      |
