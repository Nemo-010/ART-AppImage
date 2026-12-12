---
name: "Bug report - AppImage (please attach debug log)"
about: "Report crashes or other bugs. Run the AppImage with APPIMAGE_DEBUG=1 and attach the generated log file."
---

Please fill out the sections below.

## Collect the AppImage debug log (required)
1. Run the AppImage with debug enabled:
   ```sh
   APPIMAGE_DEBUG=1 ./ART.AppImage Hello.dex Hello
   ```
   - The AppImage writes a debug log and prints the path to it in the terminal.
   - Attach that file to this issue.

## Say how you started it
- Which file did you give it: a `.dex` or a `.jar`?
- Which `ART_MODE`? The default is `imageless`; try `ART_MODE=int` as well.
- Does `ART_LIST=1 ./ART.AppImage` resolve every library to a path inside the
  AppImage, or does something fall back to the host?

## Make sure to ping the maintainer of the repository when making the bug report
- Often times we miss emails because not all repositories are watched
  automatically after being made, so please ping the maintainer of the issue.

## Checklist
- [ ] I ran the AppImage with the `APPIMAGE_DEBUG=1` environment variable set.
- [ ] I attached the debug log produced by the AppImage.
- [ ] I said whether `ART_LIST=1` finds all libraries inside the AppImage.
- [ ] I pinged the maintainer of the repository.
