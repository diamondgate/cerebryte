// The system SQLite library (macOS SDK, or libsqlite3-dev on Linux).
#include <sqlite3.h>

// sqlite3_db_config is variadic, which Swift cannot call; this fixes the integer-option form.
static inline int cerebryte_sqlite3_db_config_int(sqlite3 *db, int option, int value) {
  return sqlite3_db_config(db, option, value, (int *)0);
}

// Extended result codes are computed macros, which Swift does not import.
static const int cerebryte_sqlite_cantopen_symlink = SQLITE_CANTOPEN_SYMLINK;
static const int cerebryte_sqlite_abort_rollback = SQLITE_ABORT_ROLLBACK;
static const int cerebryte_sqlite_constraint_commithook = SQLITE_CONSTRAINT_COMMITHOOK;
