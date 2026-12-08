# ExifShell — Tag Reference & Quirks

Per-source ExifTool tag quirks: places where a vendor/container stores a concept under a
nonstandard tag name, stores it somewhere else entirely, or stores nothing — so a blank
field should be checked here before assuming a parse bug.

Canonical *requested* tag list is `readAllTags` in
`ExifShell/ExifShell/Services/ExifToolService+ReadWrite.swift`. This file records
*naming/location quirks only*; do not copy the full tag list here.

## How to use / extend

- Blank or wrong field in the app? Run `exiftool -G -a -s <file>` and look for the same
  concept under a differently-named tag before touching code.
- Found a new quirk? Add a row below (concept, source/container, tag used, how the app
  handles it, a concrete example file + date), extend the fallback chain in
  `readAllMetadata()` if needed, and note it in `Documentation/CHANGELOG.md`.
- Removing a quirk: delete the row and say why in the changelog. Keep rows factual —
  verify against a real file, don't record guesses.

## Quirks

| Concept | Source / container | Tag actually used | How ExifShell handles it |
|---|---|---|---|
| Camera Make/Model | Pixel / Android MP4 (`PXL_*.mp4`) | `QuickTime:AndroidMake` / `QuickTime:AndroidModel` (JSON keys `AndroidMake`/`AndroidModel`). No `Make`/`Model`, no `QuickTime:Make`/`Model`. | Last fallback in the camera chain: `Make ?? QuickTime:Make ?? AndroidMake` (same for Model). E.g. Google / Pixel 6. Verified 2026-12-09 on `2026_01_23_1019_000_PXL.mp4` and sibling `*_PXL.mp4` files. |
| Camera Make/Model | iPhone MOV/MP4 | `QuickTime:Make` / `QuickTime:Model` (decoded via CodingKeys `QuickTime:Make`/`QuickTime:Model`) | Middle fallback in the camera chain, after plain `Make`/`Model`. |
| Description | HEIC/HEIF images | `XMP-dc:Description` — not EXIF `ImageDescription` | Read as `xmpDescription`; HEIC files are split into their own bucket on write/sanitise and only `XMP-dc:Description` is written (writing the `Description` shortcut can shadow it with an empty EXIF value). See comments in `writeDescription()` / `sanitise()`. |
| Embedded motion clip | Pixel Motion Photo JPEG (`*.MP.jpg`) | `XMP-GCamera:MotionPhoto = 1` plus an embedded MP4 (`MotionPhotoVideo`) | Keep as-is. No Motion Photo detection/stripping; archive renames don't affect the embedded metadata, and the embedded tags re-identify the file. See `Documentation/DECISIONS.md` (2026-11-26). |
| Capture date | QuickTime MP4/MOV/M4V | `QuickTime:CreationDate` — not `DateTimeOriginal` | Primary DTO source for these containers; writes propagate to `CreateDate`/`ModifyDate`/media/track dates. Other videos (MKV, etc.) use container-mapped `DateTimeOriginal`. |
| Camera Make/Model | Re-encoded/shared MP4s (e.g. `*_MSG.mp4` in the test library) | None — no `Make`/`Model`, `QuickTime:Make`/`Model`, or `AndroidMake`/`AndroidModel` present at all | Blank Camera is correct for these files, not a parse failure. Verified 2026-12-09 (`2026_01_05_1513_000_Taupo_MSG.mp4` returns no camera fields under any of the requested tags). |
