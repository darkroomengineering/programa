# Count log records, not unique tests. Parallel XCTest can omit start lines.
/^Test [Cc]ase '.+' started[. ]/ { started++; next }
/^Test [Cc]ase '.+' passed[. ]/  { passed++; next }
/^Test [Cc]ase '.+' failed[. ]/  { failed++; next }
/^Test [Cc]ase '.+' skipped[. ]/ { skipped++ }
END {
    printf "Last XCTest pass (log records) started=%d passed=%d failed=%d skipped=%d\n", started, passed, failed, skipped
}
