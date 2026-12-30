# Lists failed tests, then tests that started without a result (the test a
# timed-out pass was stuck in). Prints only identifiers that match a safe
# pattern: assertion output may include fixture data.
# Pass -v failed_only=1 to skip the unfinished list.
BEGIN { FS = "'" }
# Ghostty can write consecutive OSC 7 directory reports to the TTY without a newline.
/^\033/ { sub(/^(\033\]7;kitty-shell-cwd:\/\/[^\033\007]*\007)+/, "") }
function safe(id) { return id ~ /^[a-zA-Z0-9_ .:()\/\[\]-]+$/ }
/^Test [Cc]ase / && safe($2) {
    if ($3 ~ /^ started/) { if (!($2 in open)) { open[$2] = 1; order[++opened] = $2 } }
    else if ($3 ~ /^ (passed|failed|skipped)/) {
        delete open[$2]
        if ($3 ~ /^ failed/ && !failed_seen[$2]++) failed_ids[++failed] = $2
    }
}
END {
    for (i = 1; i <= failed && i <= 50; i++) {
        if (i == 1) print "### Failed tests (first 50)\n"
        print "    " failed_ids[i]
    }
    if (failed_only) exit
    shown = 0
    for (i = 1; i <= opened && shown < 50; i++) {
        if (!(order[i] in open) || listed[order[i]]++) continue
        if (!shown++) printf "%s### Tests started without a result (first 50)\n\n", failed ? "\n" : ""
        print "    " order[i]
    }
}
