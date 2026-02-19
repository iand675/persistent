/*
 * Extra libpq helpers for persistent-postgresql-ng.
 *
 * Provides:
 *   - hs_PQsetChunkedRowsMode: compile-time guarded wrapper for PG17+
 *   - hs_has_chunked_rows_support: reports whether chunked mode is available
 *   - hs_PQresultStatusRaw: raw int result status (bypasses Haskell enum)
 *
 * We avoid #include <libpq-fe.h> so that this file compiles without
 * needing the libpq header search path in the Cabal build.  Instead
 * we forward-declare the opaque types and functions we use.
 */

/* Opaque libpq types */
typedef struct pg_conn PGconn;
typedef struct pg_result PGresult;

/* libpq functions we call — these are resolved at link time from the
 * libpq shared library that postgresql-libpq already links against. */
extern int PQresultStatus(const PGresult *res);

/*
 * PGRES_TUPLES_CHUNK (= 12) was added in PostgreSQL 17.  We hard-code the
 * value here because the PG enum values are ABI-stable.
 *
 * For PQsetChunkedRowsMode we cannot simply call it when the header
 * doesn't declare it.  We use a weak symbol check on platforms that
 * support it (GCC/Clang) to detect availability at load time.
 */

#if defined(__GNUC__) || defined(__clang__)

/* Weak declaration: resolves to NULL if the symbol doesn't exist in
 * the linked libpq (i.e. libpq < 17). */
extern int PQsetChunkedRowsMode(PGconn *conn, int chunkSize)
    __attribute__((weak));

int hs_PQsetChunkedRowsMode(PGconn *conn, int chunkSize) {
    if (PQsetChunkedRowsMode) {
        return PQsetChunkedRowsMode(conn, chunkSize);
    }
    return 0;
}

int hs_has_chunked_rows_support(void) {
    return PQsetChunkedRowsMode != 0;
}

#else

/* Fallback for compilers without weak symbol support: no chunked mode. */
int hs_PQsetChunkedRowsMode(PGconn *conn, int chunkSize) {
    (void)conn;
    (void)chunkSize;
    return 0;
}

int hs_has_chunked_rows_support(void) {
    return 0;
}

#endif

/*
 * Return the raw ExecStatus integer for a PGresult.
 *
 * The Haskell postgresql-libpq library's resultStatus throws on unknown
 * status codes (e.g. PGRES_TUPLES_CHUNK = 12 when compiled against
 * older headers).  This helper lets us inspect the raw value and branch
 * in Haskell without hitting that failure path.
 */
int hs_PQresultStatusRaw(const PGresult *res) {
    return PQresultStatus(res);
}
