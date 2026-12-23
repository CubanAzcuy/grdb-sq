#include "CSQLiteMetadata.h"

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
) {
    return sqlite3_table_column_metadata(
        db,
        zDbName,
        zTableName,
        zColumnName,
        pzDataType,
        pzCollSeq,
        pNotNull,
        pPrimaryKey,
        pAutoinc
    );
}
