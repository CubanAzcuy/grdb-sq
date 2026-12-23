#ifndef CSQLITE_METADATA_H
#define CSQLITE_METADATA_H

#ifndef SQLITE_ENABLE_COLUMN_METADATA
#define SQLITE_ENABLE_COLUMN_METADATA 1
#endif

#include <sqlite3.h>
#include <stdint.h>

/// Thin C helper wrapping sqlite3_table_column_metadata so Swift can inspect
/// declared types and NOT NULL constraints portably across macOS/Linux.
int csqlite_table_column_metadata(
    sqlite3 *db,
    const char *zDbName,
    const char *zTableName,
    const char *zColumnName,
    const char **pzDataType,
    const char **pzCollSeq,
    int *pNotNull,
    int *pPrimaryKey,
    int *pAutoinc
);

#endif
