/* SQLite itself is compiled into this target on Android. Its header is in ../sqlite, for GRDB's GRDBSQLite module to
   find (see Android/compose-android.flags), and is not a public header here, so that there is one module with it. */
const char *csqlite_version(void);
