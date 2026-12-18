# Changes

## 0.3.0 (December 2026)

### New

* **Faster opening.** A clean close saves each file's id map and indexes in `NAME.mvx`, beside its `.mvf`. The next open loads them and reads only the part of the log written after them: about 11 times faster than 0.2.1 at 200,000 and 1,000,000 records on Linux, and 10 times on Windows. The first open of a file without an `.mvx` (after an upgrade, or after a crash) reads the whole log and is about twice as fast as 0.2.1. An `.mvx` is used only when it is whole and still matches the log and the index definitions; otherwise the log is read from the start. The `.mvf` format is unchanged, and an `.mvx` can always be deleted.
* **Less memory.** An open file takes about 40 % of the memory it did: with a file of 1,000,000 records and one index open, the process uses 103 MB instead of 258 MB.
* **Faster searches.** `Find` is three to five times faster than in 0.2.1 on files of 200,000 to 1,000,000 records, and `FindRange` and `FindPrefix` about nine times. The order of the ids is the same as before.
* **Counting without listing.** `CountFind`, `CountRange` and `CountPrefix` say how many records `Find`, `FindRange` and `FindPrefix` would list, without listing them (wire command `FINDCOUNT`, 58; `count_find`, `count_range` and `count_prefix` in the Python and Lua clients). A count takes well under a millisecond whether the answer is ten records or a million. In a field where some record has several values, a count of a range or prefix walks the range so that each record counts once. The first range or prefix count on an index after an open from an `.mvx` looks through the whole index once (about 0.1 s at 1,000,000 records).
* **Faster indexed writes.** A write that changes an indexed field is 23-29 % faster than in 0.2.1, and a change to one value of a field of many values much faster. Writes that leave indexed fields alone are unchanged.

### Compatibility

* Database folders and the `.mvf` format are unchanged, and a folder can be used by 0.2.1 and 0.3.0 in turn: 0.2.1 leaves an `.mvx` alone, and 0.3.0 then reads what 0.2.1 added to the log, or the whole log if 0.2.1 compacted it. The wire protocol is still 2, so 0.2.x clients and servers work with 0.3.0. Only the new count calls need a 0.3.0 server; an older one answers `MV_PROTOCOL`.
* A file opened from its `.mvx` does not read the log written before it, so damage there is found when the damaged record is first read rather than at open: that read answers `MV_CORRUPT`, and so does a write, delete or new index that needs the damaged record. Each record is checked once per open. Without an `.mvx` the whole log is checked at open, as before.

### Fixed

* **A damaged journal can no longer damage a file.** A journal entry with a record id that no write accepts (empty, longer than 255 bytes, or with a control character or bad UTF-8) is now skipped when the journal is applied at open; the rest of the journal is stored. Before, an empty or over-255-byte id was written to the file, and the next open cut it off or refused the whole file as damaged.
* **TLS on Windows accepts every root Windows trusts.** Windows comes with only some of its trusted root certificates and fetches the others the first time it needs one, which OpenSSL cannot make it do. So a server whose certificate came from an authority this computer had not yet needed was refused with "unable to get local issuer certificate" (or "self-signed certificate in certificate chain" when the server sends its root). Now, when OpenSSL finds no trusted root for the server's chain, Windows checks the chain and the server's name itself, fetching the root (or a missing intermediate certificate) if it needs to, and the connection goes ahead only if Windows trusts it. Any other fault in a certificate is refused as before. Linux is unchanged.
