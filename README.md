# Cello Player

Open **Cello Player.app**, choose **Open Score…**, select a PDF, enter the quarter-note tempo, and click **Play**. The original PDF and the reconstructed **Score** appear side by side. The score draws the recognized notes, rests, barlines, and clefs. Key and time signatures are displayed as text for the current measure. Use the **Notes** tab to inspect pitches and signatures by measure. Click a measure on the reconstructed score, on the PDF, or in the Notes tab to start playback there. The highlight follows playback across all available views. Middle C is C4. For multipart scores, select the cello part if the app does not select it automatically.

Right-click or press and hold anywhere in a measure in the **Score** tab to edit the nearest note or rest. You can correct its pitch or length, insert a note or rest on either side, or delete the selected symbol. Insertions and deletions shift the following music in that voice. Deleting the last note in a measure leaves a rest you can edit. Left-click or tap anywhere in a measure to play from it. After changing a symbol, press **Play** to hear the corrected score from that measure.

Use **Corrections → Undo Last Correction** to undo the most recent edit in the current movement. Cello Player automatically saves changes and undo for recognized PDFs. Use **Corrections → Save Corrected MusicXML…** to export the current movement as a separate score.

Open `Tests/Notation.musicxml` to try the reconstructed score with bass, tenor, and treble clefs.

## PDF recognition

The player calls Audiveris locally to recognize PDFs. Install the [Audiveris macOS release](https://github.com/Audiveris/audiveris/releases/latest) in `/Applications`, or point the player to an existing copy via **PDF Recognition → Choose Audiveris…**. Audiveris has [macOS installation instructions](https://audiveris.github.io/audiveris/_pages/tutorials/install/binaries/#macos-installer).

On first open, Cello Player scans the PDF and saves the recognized score locally. Later opens load the saved score and its corrections without rescanning, even if you rename or move the PDF. The app uses a SHA-256 fingerprint of the PDF contents to find the matching `.json` file in `~/Library/Application Support/CelloPlayer/PDF Scores/`. Changing the PDF produces a new fingerprint and triggers a new scan. The original PDF stays unchanged.

Clean printed or engraved scores usually give the best results. Check the displayed notes against the original. For recognition corrections, export plain MusicXML from a notation editor and open the `.musicxml` or `.xml` file directly.

Playback uses A4 = 440 Hz and a constant quarter-note tempo. It handles rests, accidentals, ties, chords, multiple voices, and simple repeats. Grace notes are omitted. For alternate endings and score jumps, measures play in printed order. The built app targets Apple Silicon and macOS 13 or later. The build script targets the architecture of the Mac where it runs.

## Build and test

With the macOS Swift command-line tools installed, run `./build.sh`. You can optionally pass an absolute output path for the `.app` bundle.

From the source directory, run the pitch and rhythm checks.

```sh
swiftc ScoreSignatures.swift Score.swift ScoreEditing.swift Synth.swift Recognition.swift PDFScoreStore.swift Tests/main.swift -o /tmp/test-cello-player
/tmp/test-cello-player Tests/Clef-and-timing.musicxml
```

If you have the two-measure `Clef Check.pdf` development sample, you can pass its path and the Audiveris launcher to run the PDF integration checks.

```sh
/tmp/test-cello-player Tests/Clef-and-timing.musicxml \
  '/path/to/Clef Check.pdf' '/Applications/Audiveris.app/Contents/MacOS/Audiveris'
```

## Linux scan service

The [scan service](service/README.md) accepts PDF uploads, runs Audiveris in the background, and returns a ticket a client can check manually. Its result contains MusicXML and the measure coordinates for the original PDF.

## Engraving engine

The app bundles the unmodified offline Verovio 6.4.1 browser toolkit. The license texts, corresponding source, and replacement instructions are in [`Resources/Notation/VEROVIO-NOTICE.txt`](Resources/Notation/VEROVIO-NOTICE.txt).
