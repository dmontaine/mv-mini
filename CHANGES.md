# Changes

## 0.3.1 (December 2026)

The data engine stands up better to full disks, power cuts and damaged files, and the record browser does more. The wire protocol is unchanged. 0.3.0 and 0.3.0.1 open and read the files this version writes.

### New

* **`mvmini-server --check FOLDER`** reads and checks every entry of a backup, or of any folder no program has open, and changes nothing. Its exit status says whether all is whole (0), something is damaged or missing (1), the folder could not be checked (2) or only the end of a file was cut short (3).
* **Backups check what they copy.** A backup of a damaged file now answers `MV_CORRUPT` with the file's name and makes no folder; before, it copied the damage and said nothing. A backup also holds `backup-list.txt`, which `--check` uses to find missing and shortened files. A backup takes longer: 0.32 s instead of 0.12 s for 323 MB.
* **`mvmini-server --flush-within MS`** answers writes before they are on the disk and flushes them every MS milliseconds. It is off by default. **With it, a power cut can lose the last moment's acknowledged writes.** One connection writing 100-byte records made about 64,000 writes a second instead of 960, and 32 connections 117,000 instead of 10,400. Chapter 16 of the book says what is and is not at risk.

* **The record browser (`mvbrowser`) does more, and more safely.**
  * It finds a record by its id, or records by a value in an indexed field, whole or by how it begins. `mvbrowser WHERE FILE ID` opens any record; before, one past the first 500 was silently not opened.
  * It asks before changes that are not saved are lost. When somebody else changed the same field meanwhile, it shows both versions and asks which to keep, field by field. A record somebody deleted is not brought back unasked.
  * A field's values and subvalues are edited one on a line.
  * *Undo* takes back the last save or delete, unless somebody changed the record since.
  * It shows what the dictionary says of a field, marks a value that does not convert, and can show every value as stored.
  * A record is copied to the clipboard, and records are exported as CSV or JSON.
  * Errors are in plain words. Ctrl+S saves, F5 reloads, Ctrl+N makes a record, Ctrl+G goes to an id.
  * A new record is in the file once it is saved, not before.

### Fixed

* **A `]` or `\` typed in the record browser is stored as it is.** It became a value or subvalue mark, so a path or a bracket typed into any field was split.
* **The record browser no longer stores a wrong number in a field that has an output conversion and no input conversion.** 13.50 typed in a field shown through `MD2` was stored as `13.50`, not 1350. Such a value is now refused, with the reason.

* **A full disk no longer stops a file from opening.** A file due for compaction could not be opened when there was no room for the new copy, and a full disk was tried again at every write. The file now opens and works as it is, and compaction is tried again after some minutes.
* **A power cut while several sessions write no longer closes the file.** The disk may store later writes and not earlier ones. Such a file answered `MV_CORRUPT` at the next open, although nothing acknowledged was lost. It is now cut off at the first write that is missing, and the server prints a line saying so. Damage that a power cut cannot explain still answers `MV_CORRUPT`, and the file is left alone. To know the two apart, the engine writes a small mark (31 bytes) before entries written while others wait for their flush; this costs 1 to 4 % of the writes a second with 8 to 32 connections, and nothing with one.
* **A refused commit stays refused.** When the flush of a transaction on one file failed, `Commit` answered `MV_IO`, but the transaction could be there at the next open.
* **Damage at the very end of a cleanly closed file is reported.** It was cut off as if it were a torn write.
* **Files left by an interrupted compaction are removed** when the folder is next opened or the file is deleted. They took up space for good.
* **Applying a journal is faster.** Each file is flushed once at the end, not at every write: 6 flushes at most instead of 242 for 120 writes to two files.

### Compatibility

* The layout of an `.mvf` entry is unchanged. A file that a power cut left with a gap must be opened once by this version before 0.3.0.1 can open it. A gap in what 0.3.0.1 or older wrote is still reported as `MV_CORRUPT`, because those versions write no marks.
* If a file was not closed cleanly, damage to what was written since the last flush but one cannot be told from a write that was cut short, and is cut off. The same is true of everything a `--no-sync` run wrote.
