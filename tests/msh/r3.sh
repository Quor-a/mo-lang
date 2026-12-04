echo "a=[$(echo hi)]"
echo "arith=$(( (1+2)*3 ))"
p=/usr/lib/x.so
echo "${p%/*}|${p##*/}|${p#/usr}|${p%.*}"
e=""
echo "[${e:-def}][${e:=set}][${e:+yes}]"
