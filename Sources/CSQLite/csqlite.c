/* Android's own SQLite is not for apps, so the app brings one. Elsewhere the system's is used and this is empty. */
#include "include/csqlite.h"
#ifdef __ANDROID__
#include "sqlite/sqlite3.c"
const char *csqlite_version(void) { return sqlite3_libversion(); }
#else
const char *csqlite_version(void) { return ""; }
#endif
