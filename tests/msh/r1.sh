x=1
if [ $x -eq 1 ]; then echo one; elif [ $x -eq 2 ]; then echo two; else echo other; fi
while [ $x -lt 3 ]; do echo "w$x"; x=$((x+1)); done
for v in a b c; do echo "f$v"; done
case abc in
  a*) echo pre-a ;;
  *bc) echo suf-bc ;;
  z) echo z ;;
esac
