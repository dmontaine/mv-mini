/* test_libmvmini -- libmvmini.so from C: the header, the ownership rules, threads the library
 * did not make, and the signals it must leave alone.  Built and run by ./build.sh test when a C
 * compiler is there:
 *
 *     cc -O2 -Ilibmvmini libmvmini/test_libmvmini.c -Lbin -lmvmini -Wl,-rpath,'$ORIGIN' -lpthread \
 *        -o bin/test_libmvmini
 *     bin/test_libmvmini [FOLDER]           default: a new folder under $TMPDIR or /tmp (%TEMP% on Windows)
 *   Windows (MSYS2's UCRT64 gcc; .\build.ps1 test does this when it finds it):
 *     gcc -O2 -Ilibmvmini libmvmini/test_libmvmini.c bin/libmvmini.dll -static -o bin/test_libmvmini.exe
 */
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "libmvmini.h"

static int checks, failures;

#define CHECK(cond, what) do { checks++; if (!(cond)) { failures++; \
    fprintf(stderr, "FAILED: %s (line %d)\n", what, __LINE__); } } while (0)

/* runs a command given as NUL-ended strings; the reply is the caller's */
static int run(mv_db *db, mv_reply **r, int argc, const char *const *argv)
{
    return mv_exec(db, argc, argv, NULL, r);
}

#define THREADS 8
#define ROUNDS 200

struct worker { mv_db *db; int errors; };

/* a locked increment of COUNTER 1, ROUNDS times, on a session of its own */
static void *work(void *p)
{
    struct worker *w = p;
    for (int i = 0; i < ROUNDS; i++) {
        const char *readu[] = { "7", "C", "1", "10000" };
        mv_reply *r;
        int st = run(w->db, &r, 4, readu);
        long n = (st == MV_OK) ? atol(r->results[0]) : (st == MV_NOT_FOUND ? 0 : -1);
        mv_free(r);
        if (n < 0) { w->errors++; continue; }
        char buf[32];
        snprintf(buf, sizeof buf, "%ld", n + 1);
        const char *write[] = { "8", "C", "1", buf };
        if (run(w->db, &r, 4, write) != MV_OK) w->errors++;
        mv_free(r);
    }
    return NULL;
}

int main(int argc, char **argv)
{
    char folder[512];
    if (argc > 1) snprintf(folder, sizeof folder, "%s", argv[1]);
    else {
#ifdef _WIN32
        const char *t = getenv("TEMP");
        snprintf(folder, sizeof folder, "%s/test_libmvmini.%d", t && *t ? t : ".", (int)getpid());
#else
        const char *t = getenv("TMPDIR");
        snprintf(folder, sizeof folder, "%s/test_libmvmini.%d", t && *t ? t : "/tmp", (int)getpid());
#endif
    }

    /* the library is loaded and started by now: it must have left SIGPIPE and SIGINT alone */
#ifdef _WIN32
    /* Windows has no SIGPIPE and no sigaction: signal() gives the handler there was */
    void (*h)(int);
    h = signal(SIGINT, SIG_DFL);
    CHECK(h == SIG_DFL, "SIGINT left as the host had it");
    h = signal(SIGSEGV, SIG_DFL);
    CHECK(h == SIG_DFL, "SIGSEGV left as the host had it");
#else
    struct sigaction sa;
    sigaction(SIGPIPE, NULL, &sa);
    CHECK(sa.sa_handler == SIG_DFL, "SIGPIPE left as the host had it");
    sigaction(SIGINT, NULL, &sa);
    CHECK(sa.sa_handler == SIG_DFL, "SIGINT left as the host had it");
    sigaction(SIGSEGV, NULL, &sa);
    CHECK(sa.sa_handler == SIG_DFL, "SIGSEGV left as the host had it");
#endif

    CHECK(strcmp(mv_version(), "") != 0, "mv_version");
    CHECK(mv_protocol() >= 2, "mv_protocol");
    CHECK(strcmp(mv_status_text(MV_NOT_FOUND), "not found") == 0, "mv_status_text");

    mv_db *db, *db2;
    char *msg;
    CHECK(mv_open(NULL, 1, &db, &msg) == MV_BAD_ARGUMENT && db == NULL && msg != NULL, "mv_open(NULL)");
    mv_free(msg);
    int st = mv_open(folder, 1, &db, &msg);
    CHECK(st == MV_OK && msg == NULL, "mv_open");
    if (st != MV_OK) { fprintf(stderr, "%s: %s\n", folder, msg); return 1; }
    CHECK(mv_open(folder, 1, &db2, &msg) == MV_IN_USE && db2 == NULL, "a second mv_open is MV_IN_USE");
    mv_free(msg);

    mv_reply *r;
    const char *mk[] = { "2", "C" };
    CHECK(run(db, &r, 2, mk) == MV_OK && r->status == MV_OK && r->count == 0, "CreateFile");
    mv_free(r);
    CHECK(run(db, &r, 2, mk) == MV_FILE_EXISTS, "CreateFile again");
    mv_free(r);

    /* bytes with a NUL and the marks go in and come back whole */
    const char rec[] = "a\0b\x1d" "c\x1e" "d";
    const char *w[] = { "8", "C", "bin", rec };
    size_t wl[] = { 1, 1, 3, sizeof rec - 1 };
    CHECK(mv_exec(db, 4, w, wl, &r) == MV_OK, "Write with a NUL");
    mv_free(r);
    const char *rd[] = { "6", "C", "bin" };
    CHECK(run(db, &r, 3, rd) == MV_OK && r->count == 1 && r->lengths[0] == sizeof rec - 1
          && memcmp(r->results[0], rec, sizeof rec - 1) == 0 && r->results[0][r->lengths[0]] == 0,
          "Read gives the bytes back");
    mv_free(r);
    const char *nf[] = { "6", "C", "nope" };
    CHECK(run(db, &r, 3, nf) == MV_NOT_FOUND && r->message_len > 0, "Read a missing record");
    mv_free(r);
    const char *bad[] = { "999" };
    CHECK(run(db, &r, 1, bad) == MV_PROTOCOL, "an unknown command");
    mv_free(r);
    CHECK(mv_exec(db, 0, NULL, NULL, &r) == MV_PROTOCOL, "no command");
    mv_free(r);
    CHECK(mv_exec(NULL, 1, bad, NULL, &r) == MV_NOT_OPEN, "a NULL handle");
    mv_free(r);
    CHECK(mv_exec(db, 3, rd, NULL, NULL) == MV_OK, "reply NULL: the status alone");

    /* threads of this program, each with its own session: no increment may be lost */
    pthread_t t[THREADS];
    struct worker ws[THREADS];
    for (int i = 0; i < THREADS; i++) {
        ws[i].errors = 0;
        CHECK(mv_open_session(db, &ws[i].db, NULL) == MV_OK, "mv_open_session");
        pthread_create(&t[i], NULL, work, &ws[i]);
    }
    int errors = 0;
    for (int i = 0; i < THREADS; i++) {
        pthread_join(t[i], NULL);
        errors += ws[i].errors;
        CHECK(mv_close(ws[i].db) == MV_OK, "mv_close a session");
    }
    CHECK(errors == 0, "no worker errors");
    const char *rc[] = { "6", "C", "1" };
    char want[32];
    snprintf(want, sizeof want, "%d", THREADS * ROUNDS);
    CHECK(run(db, &r, 3, rc) == MV_OK && strcmp(r->results[0], want) == 0, "every increment counted");
    printf("test_libmvmini: %d threads x %d locked increments = %s\n", THREADS, ROUNDS, r ? r->results[0] : "?");
    mv_free(r);

    CHECK(mv_close(db) == MV_OK, "mv_close");
    CHECK(mv_close(NULL) == MV_NOT_OPEN, "mv_close(NULL)");
    /* closed: the folder can be opened again */
    CHECK(mv_open(folder, 0, &db, NULL) == MV_OK, "open again after close");
    CHECK(run(db, &r, 3, rc) == MV_OK && strcmp(r->results[0], want) == 0, "the data is there");
    mv_free(r);
    mv_close(db);

    if (argc <= 1) {
        char cmd[600];
#ifdef _WIN32
        for (char *c = folder; *c; c++) if (*c == '/') *c = '\\';   /* cmd takes / for a switch */
        snprintf(cmd, sizeof cmd, "rmdir /s /q \"%s\"", folder);
#else
        snprintf(cmd, sizeof cmd, "rm -rf '%s'", folder);
#endif
        if (system(cmd) != 0) fprintf(stderr, "could not remove %s\n", folder);
    }
    printf("test_libmvmini: %d checks, %d failed\n", checks, failures);
    return failures ? 1 : 0;
}
