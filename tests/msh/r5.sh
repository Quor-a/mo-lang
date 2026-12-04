trap 'echo bye' EXIT
echo mid
command -v sh
command -v nosuch9 || echo nf
echo "cap[$(command -v echo)]"
true &&
echo cont1
false ||
echo or2
