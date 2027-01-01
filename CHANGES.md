# Changes

## 0.3.2 (December 2026)

Repairs to what the data engine does when a disk fails to read or flush. The wire protocol and the file formats are unchanged. 0.3.0 and 0.3.1 open and read the files this version writes.

### Fixed

* **A disk error while a folder opens no longer loses data.**
  * A transaction's journal that could not be read was removed, and with it a transaction that was already answered as stored in some files and not in others. The open now answers `MV_IO` and keeps the journal for the next one.
  * A file whose end could not be read could be cut short. It is now left alone.
  * A record missed while the saved indexes were brought up to date left an index without it. The indexes are now built again.
* **A refused write no longer comes back.** With several sessions writing, a write that answered `MV_IO` could be there again after a restart. It is now taken out of the file, unless another session's transaction or a compaction had already flushed that file: then it may be stored all the same. If the disk refuses the repair too, the message says so. A write answered `MV_OK` is never taken out.
* **A folder without its catalog is not taken for an empty one.** When `_catalog.mvf` was missing or empty, a new one was made and the data files were forgotten; creating a file of the same name then deleted the old one. The folder now answers `MV_CORRUPT` and nothing is changed: put the catalog back from a backup. A data file the catalog doesn't know is kept as `NAME.mvf.kept`.
* **A failed read of the catalog no longer empties a file's entry.** Defining a field, or setting a limit, at that moment could drop the file's other fields and indexes from the catalog.
* **`WriteIf` does not take a record it can't read for one that isn't there.** It could write over it. It now answers `MV_IO`, as does `ReadStamp`.
* **An index that could not be built leaves nothing behind.** It was listed, and found nothing.
* **A backup fails when a file's size or end can't be read,** and no longer touches the unfinished folder of another backup to the same place.
* **Every cut at the end of a file is reported,** on the server's output and in `OnNote`.
* **`--check`** answers 1 for a folder whose catalog is missing, and for a journal it can't read.
* **Importing a dictionary checks all of every line before it changes anything,** in all four clients. A description that was not UTF-8, or a field number that is not digits alone (`12abc`, `+7`), was found only after the old dictionary was cleared.
* **The record browser keeps the earlier export when a new one to the same file fails.**

### New

* `libmvmini.h` has the constants `MV_SYNC_DEFAULT`, `MV_SYNC_ON` and `MV_SYNC_OFF`.
