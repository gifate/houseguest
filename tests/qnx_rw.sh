#!/bin/sh
# Guest side of the Houseguest read/write tests (driven by tests/run_rw.ps1).
# usage: qnx_rw.sh h2g|g2h|exec|sigint|alive
S=/host/hgtest/gw-test
SIZES="0 1 4095 4096 4097 1048576 67108864"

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
    # (a 256 MB read takes about 0.2 s here; the signal comes at 0.05 s)
    big=$S/h2g/big256.bin
    stats() { slay -s SIGHUP houseguestd; sleep 0.2; l=$(grep '^stats:' /tmp/gw.log | tail -1); echo ${l##*unblocked=}; }
    before=$(stats)
    /data/home/root/hgtest sigint $big
    after=$(stats)
    if [ -n "$after" ] && [ "$after" -gt "${before:-0}" ]; then echo "PASS the read was cut short inside houseguestd (unblocked $before -> $after)"
    else echo "FAIL the signal did not reach houseguestd mid-read (unblocked $before -> $after)"; fi
    if ls $S > /dev/null 2>&1 && head -c 4 $big > /dev/null; then echo "PASS houseguestd still serves after SIGINT"
    else echo "FAIL houseguestd stopped serving after SIGINT"; fi
    ;;
alive)
    pidin -p houseguestd -f a > /dev/null 2>&1 && echo "PASS houseguestd alive" || echo "FAIL houseguestd not running"
    ;;
esac
