F() { echo "n=$# a1=$1"; "$@"; echo "after=$?"; }
F echo hello
echo hi > /tmp/o1.txt
cat /tmp/o1.txt
echo err-line 1>&2
