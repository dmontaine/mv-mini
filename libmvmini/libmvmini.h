/* libmvmini.h -- MV Mini's engine as a C library (libmvmini.so): a database folder opened in
 * your own process, with no server.  For C, for Python through ctypes (clients/python/mvmini.py,
 * open_folder), for LuaJIT's FFI, and for anything else that can call C.
 *
 * Built by ./build.sh into bin/libmvmini.so from libmvmini/libmvmini.pas.  Link with -lmvmini (and
 * -L/-rpath to where it is), or dlopen it.
 *
 *     #include "libmvmini.h"
 *
 *     mv_db *db;
 *     char *msg;
 *     if (mv_open("./data", 1, &db, &msg) != MV_OK) {
 *         fprintf(stderr, "%s\n", msg);
 *         mv_free(msg);
 *         return 1;
 *     }
 *     const char *args[] = { "6", "CUSTOMERS", "1" };          // CMD_READ file id
 *     mv_reply *r;
 *     if (mv_exec(db, 3, args, NULL, &r) == MV_OK)
 *         fwrite(r->results[0], 1, r->lengths[0], stdout);     // the record, bytes and marks
 *     else
 *         fprintf(stderr, "%s\n", r ? r->message : "no memory");
 *     mv_free(r);
 *     mv_close(db);
 *
 * THE MODEL.  The API is the wire protocol of mvmini-server (book, appendix A) with no wire.
 * mv_exec runs one COMMAND -- its number (the CMD_ numbers below, as decimal text) and its
 * arguments -- and answers what the server would: a status (MV_OK or why not), a message
 * (the text of the error, often "" when the status says it all) and the results.  The commands,
 * their arguments and results are the protocol's; the clients' calls (Read, WriteU, SelectPage
 * ...) are each one command, so a client maps its calls onto mv_exec exactly as it maps them
 * onto the wire.  CMD_HELLO is the wire's alone: here mv_version and mv_protocol say it.
 *
 * Every argument and result is BYTES WITH A LENGTH.  Records hold the marks (FM 0x1D, VM 0x1E,
 * SVM 0x1F) and may hold NUL bytes; each result also has a NUL after its last byte, so text can
 * be used as a C string when it holds none.  Numbers are decimal text, as on the wire.
 *
 * A HANDLE (mv_db *) is one SESSION, with its own locks, transaction and watches -- what one
 * connection is to the server.  mv_open opens the folder and gives the first session;
 * mv_open_session gives more on the same open folder.  The folder stays open until the last
 * session's mv_close.  The process owns the folder: an exclusive OS lock (flock on
 * FOLDER/mvmini.lock) keeps out another program, a server, and a second mv_open of the same
 * folder in this process (MV_IN_USE); mvmini-server gets MV_IN_USE in turn.  An embedded
 * session is an admin session (Backup, SetAudit ... are allowed).
 *
 * OWNERSHIP.
 *   - Strings the library hands back -- an mv_open/mv_open_session error message and an
 *     mv_reply -- are the caller's, and are given back with mv_free (one call each: a reply is
 *     one block, its arrays and bytes included).  Never free() them, never free a part of a
 *     reply.  mv_free(NULL) does nothing.
 *   - mv_version and mv_status_text return the library's own constant strings: never freed.
 *   - Arguments passed in are only read during the call; the library keeps no pointer to them.
 *   - A handle is the library's until mv_close, which frees it; don't use it after.
 *
 * THREADS.  The library is safe from any thread, including threads it did not make (the
 * host's: Python's, a C program's pthreads); the first call from a thread sets it up and it is
 * cleaned up when the thread ends.  A HANDLE IS FOR ONE THREAD AT A TIME: give each thread its
 * own (mv_open_session), or serialise the calls on one.  Sessions run their commands at the
 * same time, the engine locking what it shares; a command that waits (ReadU, Lock with a wait,
 * WaitChange) blocks only its own thread.  mv_open_session needs its owner handle open for the
 * length of the call.
 *
 * SIGNALS AND ERRORS.  The library installs no signal handler, leaves SIGPIPE as the host set
 * it, and keeps the host's floating-point settings.  No exception crosses into the caller:
 * anything unexpected inside is answered as MV_IO with its text in the message.  Data
 * already written is safe whenever the process ends; close every handle before exit all the
 * same, so a folder opened with sync_writes = 0 flushes its last writes.
 *
 * NOT HERE (yet): write hooks, extensions written in Pascal and Lua commands, which a Pascal
 * program embedding MV Mini can register (unit MvEmbedded); CMD_CALL answers MV_NO_EXTENSION.
 */
#ifndef LIBMVMINI_H
#define LIBMVMINI_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ---- statuses (MvMini's MV_ numbers; an extension's own start at MV_USER) */
enum {
    MV_OK = 0,            MV_NOT_FOUND = 1,       MV_LOCKED = 2,          MV_NOT_LOCKED = 3,
    MV_NO_FILE = 4,       MV_FILE_EXISTS = 5,     MV_BAD_NAME = 6,        MV_BAD_UTF8 = 7,
    MV_NO_INDEX = 8,      MV_INDEX_EXISTS = 9,    MV_NOT_OPEN = 10,       MV_ALREADY_OPEN = 11,
    MV_IN_USE = 12,       MV_IO = 13,             MV_CORRUPT = 14,        MV_PROTOCOL = 15,
    MV_NETWORK = 16,      MV_DENIED = 17,         MV_BAD_ARGUMENT = 18,   MV_BAD_CONVERSION = 19,
    MV_NO_EXTENSION = 20, MV_EXTENSION_FAILED = 21, MV_CHANGED = 22,      MV_TOO_LARGE = 23,
    MV_FULL = 24,         MV_NO_TRANSACTION = 25, MV_IN_TRANSACTION = 26, MV_REFUSED = 27,
    MV_VERSION = 28,
    MV_USER = 1000
};

/* ---- CMD_SETFILESYNC's second argument, as decimal text: as the folder was opened, every write
 * flushed, or none (a power cut may then lose the last ones) */
enum {
    MV_SYNC_DEFAULT = 0,  MV_SYNC_ON = 1,         MV_SYNC_OFF = 2
};

/* ---- command numbers: the first argument of mv_exec, as decimal text ("6" for CMD_READ).
 * The arguments of each are the protocol's (book, appendix A; mvmini/mvmini.pas shows each
 * call's command). */
enum {
    CMD_HELLO = 1,        CMD_CREATEFILE = 2,   CMD_DELETEFILE = 3,   CMD_LISTFILES = 4,
    CMD_COMPACT = 5,      CMD_READ = 6,         CMD_READU = 7,        CMD_WRITE = 8,
    CMD_WRITEU = 9,       CMD_DELETE = 10,      CMD_EXISTS = 11,      CMD_READV = 12,
    CMD_WRITEV = 13,      CMD_SELECT = 14,      CMD_COUNT = 15,       CMD_NEXTID = 16,
    CMD_LOCK = 17,        CMD_UNLOCK = 18,      CMD_UNLOCKALL = 19,   CMD_CREATEINDEX = 20,
    CMD_DELETEINDEX = 21, CMD_LISTINDEXES = 22, CMD_FIND = 23,        CMD_DEFINEFIELD = 24,
    CMD_REMOVEFIELD = 25, CMD_GETFIELD = 26,    CMD_LISTFIELDS = 27,  CMD_CALL = 28,
    CMD_LISTEXT = 29,     CMD_PING = 30,        CMD_READMANY = 31,    CMD_WRITEMANY = 32,
    CMD_READSTAMP = 33,   CMD_WRITEIF = 34,     CMD_SELECTPAGE = 35,  CMD_FINDRANGE = 36,
    CMD_FINDPREFIX = 37,  CMD_BEGIN = 38,       CMD_COMMIT = 39,      CMD_ROLLBACK = 40,
    CMD_INTXN = 41,       CMD_LOCKSHARED = 42,  CMD_LOCKFILE = 43,    CMD_UNLOCKFILE = 44,
    CMD_WATCH = 45,       CMD_UNWATCH = 46,     CMD_WAITCHANGE = 47,  CMD_STATS = 48,
    CMD_SETFILESYNC = 49, CMD_SETLIMITS = 50,   CMD_FILEINFO = 51,    CMD_NEXTSEQ = 52,
    CMD_SETSEQ = 53,      CMD_GETDICT = 54,     CMD_BACKUP = 55,      CMD_SETAUDIT = 56,
    CMD_GETAUDIT = 57,    CMD_FINDCOUNT = 58
};

/* A session on an open folder.  Opaque. */
typedef struct mv_db mv_db;

/* What mv_exec answers: one block from the library, given back with mv_free. */
typedef struct mv_reply {
    int32_t status;                 /* MV_OK, or why not (also mv_exec's return value) */
    int32_t count;                  /* how many results */
    const char *message;            /* the error's text, NUL after it; "" when there is none */
    size_t message_len;
    const char *const *results;     /* count results, each with a NUL after its last byte */
    const size_t *lengths;          /* their lengths in bytes (the NUL not counted) */
} mv_reply;

/* The MV Mini release ("0.3.2") and the wire protocol whose commands mv_exec runs (2).
 * Constant strings: not freed. */
const char *mv_version(void);
int mv_protocol(void);

/* A status in words ("not found"), for a message that came back "".  Constant: not freed. */
const char *mv_status_text(int status);

/* Opens the database folder (made if missing) and gives its first session in *db.
 * sync_writes: 1 flushes each write to the disk before answering; 0 lets the system flush
 * them (faster; a power cut may lose the last ones).
 * MV_OK; MV_IN_USE when another program, a server or another mv_open has the folder;
 * MV_VERSION for a folder from a newer MV Mini; MV_IO, MV_CORRUPT ...; MV_BAD_ARGUMENT for a
 * NULL or empty folder.  On failure *db is NULL and, when message is not NULL, *message is
 * the reason (mv_free it); on success *message is NULL. */
int mv_open(const char *folder, int sync_writes, mv_db **db, char **message);

/* Another session on owner's open folder, in *db: for another thread.  MV_OK, or MV_NOT_OPEN
 * for a NULL owner; *message as mv_open's. */
int mv_open_session(mv_db *owner, mv_db **db, char **message);

/* Runs one command on the session: argv[0] the command's number as text, then its arguments.
 * lens[i] is argv[i]'s length in bytes; lens may be NULL when every argument is a NUL-ended
 * string.  Returns the status, and puts the whole answer in *reply (mv_free it), unless reply
 * is NULL.  *reply is NULL only when the library ran out of memory making it (MV_IO).
 * MV_NOT_OPEN for a NULL handle; MV_PROTOCOL for an unknown command or the wrong number of
 * arguments.  (A handle mv_close freed must not be passed again: it is gone.) */
int mv_exec(mv_db *db, int argc, const char *const *argv, const size_t *lens, mv_reply **reply);

/* Gives back what the library handed out: a reply or a message.  NULL is fine. */
void mv_free(void *p);

/* Ends the session: its locks are let go, its transaction rolled back, its watches dropped.
 * The last session's close closes the folder and lets go of it.  Frees the handle.  MV_OK,
 * or MV_NOT_OPEN for NULL. */
int mv_close(mv_db *db);

#ifdef __cplusplus
}
#endif

#endif /* LIBMVMINI_H */
