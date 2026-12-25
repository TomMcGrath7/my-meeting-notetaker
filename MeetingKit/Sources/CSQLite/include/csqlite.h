// The part of SQLite the search index uses. On a Mac the system's own header is there. The Linux box
// that runs the tests has the library but not the header, so the few functions are declared here.
// Their signatures are SQLite's stable public interface (https://sqlite.org/c3ref/funclist.html).
#ifndef MEETINGKIT_CSQLITE_H
#define MEETINGKIT_CSQLITE_H

#if __has_include(<sqlite3.h>)
#include <sqlite3.h>
#else

typedef struct sqlite3 sqlite3;
typedef struct sqlite3_stmt sqlite3_stmt;
typedef long long sqlite3_int64;
typedef void (*sqlite3_destructor_type)(void *);

#define SQLITE_OK 0
#define SQLITE_ERROR 1
#define SQLITE_BUSY 5
#define SQLITE_IOERR 10
#define SQLITE_CORRUPT 11
#define SQLITE_CANTOPEN 14
#define SQLITE_NOTADB 26
#define SQLITE_ROW 100
#define SQLITE_DONE 101
#define SQLITE_OPEN_READONLY 0x00000001
#define SQLITE_OPEN_READWRITE 0x00000002
#define SQLITE_OPEN_CREATE 0x00000004
#define SQLITE_OPEN_FULLMUTEX 0x00010000

int sqlite3_open_v2(const char *filename, sqlite3 **db, int flags, const char *vfs);
int sqlite3_close_v2(sqlite3 *);
const char *sqlite3_errmsg(sqlite3 *);
int sqlite3_busy_timeout(sqlite3 *, int ms);
int sqlite3_exec(sqlite3 *, const char *sql, int (*callback)(void *, int, char **, char **), void *, char **errmsg);
void sqlite3_free(void *);
int sqlite3_prepare_v2(sqlite3 *db, const char *sql, int bytes, sqlite3_stmt **stmt, const char **tail);
int sqlite3_step(sqlite3_stmt *);
int sqlite3_reset(sqlite3_stmt *);
int sqlite3_clear_bindings(sqlite3_stmt *);
int sqlite3_finalize(sqlite3_stmt *);
int sqlite3_bind_text(sqlite3_stmt *, int index, const char *, int bytes, void (*)(void *));
int sqlite3_bind_int64(sqlite3_stmt *, int index, sqlite3_int64);
int sqlite3_bind_double(sqlite3_stmt *, int index, double);
int sqlite3_bind_null(sqlite3_stmt *, int index);
const unsigned char *sqlite3_column_text(sqlite3_stmt *, int col);
int sqlite3_column_bytes(sqlite3_stmt *, int col);
sqlite3_int64 sqlite3_column_int64(sqlite3_stmt *, int col);
double sqlite3_column_double(sqlite3_stmt *, int col);

#endif
#endif
