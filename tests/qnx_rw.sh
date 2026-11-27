#!/bin/sh
# Guest side of the Houseguest read/write tests (driven by tests/run_rw.ps1).
# usage: qnx_rw.sh h2g|g2h|chunk|mv|rmr|exec|sigint|alive
# Every result is a "PASS ..." or "FAIL ..." line ("HASH"/"BACK" lines are checked on the host).
S=/host/hgtest/hg-test
SIZES="0 1 4095 4096 4097 1048576 67108864"
B=${HG_BIN:-/data/home/root}      # where hgtest is (run_rw.ps1 -GuestBin)

case "$1" in
h2g)
    # files written on Windows: compare sha256 read through /host
    while read name want; do
        [ -z "$name" ] && continue
        set -- $(openssl dgst -sha256 -r "$S/h2g/$name")
        if [ "$1" = "$want" ]; then echo "PASS host->qnx sha256 $name"
        else echo "FAIL host->qnx sha256 $name (got $1)"; fi
    done < $S/h2g/manifest.txt
    ;;
g2h)
    # files made on QNX, copied into the share; the host checks the hashes
    mkdir -p $S/g2h
    for n in $SIZES; do
        f=/tmp/g2h_$n
        if [ $n -eq 0 ]; then : > $f; else openssl rand -out $f $n; fi
        cp $f $S/g2h/s$n.bin || echo "FAIL qnx->host cp s$n.bin"
        set -- $(openssl dgst -sha256 -r $f)
        echo "HASH s$n.bin $1"
        set -- $(openssl dgst -sha256 -r $S/g2h/s$n.bin)
        echo "BACK s$n.bin $1"
        rm -f $f
    done
    ;;
chunk)
    # one write() and one read() call around the 512 KB transfer chunk of houseguestd
    mkdir -p $S/g2h
    for n in 524287 524288 524289 1000000 1048577; do
        openssl rand -out /tmp/r_$n $n
        dd if=/tmp/r_$n of=$S/g2h/c_$n.bin bs=$n count=1 2>/dev/null
        dd if=$S/g2h/c_$n.bin of=/tmp/b_$n bs=2000000 count=1 2>/dev/null
        set -- $(openssl dgst -sha256 -r /tmp/r_$n); a=$1
        set -- $(openssl dgst -sha256 -r /tmp/b_$n); b=$1
        echo "HASH c_$n.bin $a"
        if [ "$a" = "$b" ]; then echo "PASS one read() of $n bytes returns what one write() stored"
        else echo "FAIL one read() of $n bytes differs from the write"; fi
        rm -f /tmp/r_$n /tmp/b_$n
    done
    ;;
mv)
    # rename across resource managers: mv falls back to copy + unlink
    want="moved $$"
    echo "$want" > /tmp/mv_src
    if mv /tmp/mv_src $S/mv_dst && [ ! -e /tmp/mv_src ] && [ "$(cat $S/mv_dst)" = "$want" ]; then echo "PASS mv /tmp -> /host"
    else echo "FAIL mv /tmp -> /host"; fi
    if mv $S/mv_dst /tmp/mv_back && [ ! -e $S/mv_dst ] && [ "$(cat /tmp/mv_back)" = "$want" ]; then echo "PASS mv /host -> /tmp"
    else echo "FAIL mv /host -> /tmp"; fi
    rm -f /tmp/mv_src /tmp/mv_back
    ;;
rmr)
    # rm -r keeps each directory open while it removes it (Windows refuses to remove an open directory)
    for flag in -r -rf; do
        d=$S/rmtree$flag
        mkdir -p "$d/sub/deeper" && echo a > "$d/f1" && echo b > "$d/sub/f2" && echo c > "$d/sub/deeper/f3"
        if rm $flag "$d" 2>/tmp/rm.err && [ ! -e "$d" ]; then echo "PASS rm $flag removes a directory tree"
        else echo "FAIL rm $flag: $(head -2 /tmp/rm.err | tr '\n' ' ')"; rmdir "$d/sub/deeper" "$d/sub" "$d" 2>/dev/null; fi
    done
    ;;
exec)
    # run a program straight from the share (built on Windows, no copy)
    chmod +x $S/bin/hgprobe 2>/dev/null
    if $S/bin/hgprobe info > /tmp/exec.out 2>&1; then
        echo "PASS exec from share: $(head -1 /tmp/exec.out)"
    else
        echo "FAIL exec from share: $(head -3 /tmp/exec.out | tr '\n' ' ')"
    fi
    ;;
sigint)
    # one 256 MB read(), interrupted with SIGINT while houseguestd is copying
    # (the signal comes 20 ms after the read starts, long before it can end).
    # The host compares houseguestd's "unblocked" count before and after.
    big=$S/h2g/big256.bin
    $B/hgtest sigint $big
    if ls $S > /dev/null 2>&1 && head -c 4 $big > /dev/null; then echo "PASS houseguestd still serves after SIGINT"
    else echo "FAIL houseguestd stopped serving after SIGINT"; fi
    ;;
alive)
    # pidin exits 0 even for a process that does not exist: count its lines (one per process) and use
    # /host once. Started without flags, houseguestd is two processes: the supervisor and the worker.
    n=$(pidin -p houseguestd -f aN 2>/dev/null | grep -c houseguestd)
    if [ "${n:-0}" -eq 2 ] && ls /host/hgtest > /dev/null 2>&1; then echo "PASS houseguestd alive (supervisor and worker) and /host answers${2:+ ($2)}"
    else echo "FAIL houseguestd not running as supervisor and worker, or /host not answering (processes: ${n:-0})${2:+ ($2)}"; fi
    ;;
*)
    echo "FAIL qnx_rw.sh: unknown step '$1'"
    ;;
esac
exit 0
